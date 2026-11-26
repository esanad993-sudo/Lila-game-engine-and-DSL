//! ============================================================================
//! opt::render — STAGE 3: THE EMITTERS (v77)
//! ============================================================================
//!
//! Flat single-pass string emission (no IR objects, no AST — the pre-
//! allocated buffer doctrine). The emitted `generated_renderer.zig` is a
//! SELF-CONTAINED ABI-8 drop-in for runtime/src/mosaic.zig: its own extern
//! rows (byte-for-byte the ABI layouts, comptime-pinned), its own
//! build/prep/plan/bins/render/trace/normal — never importing mosaic.zig.
//!
//! THE TWO PLANES (docs/OPT_RENDER.md section 0):
//!   * the GEOMETRY plane (buildTable/prepFrame/binning/trace/normal) is
//!     emitted under the four laws, byte-identical to the oracle on
//!     normalized specs (gate RG1);
//!   * the STYLE plane (the fused cel/ramp/LUT kernel on the winner)
//!     computes different bits BY DESIGN — pinned by the independent
//!     reference with measured tolerance (gate RG3).
//!
//! Every `verbatim` section below is transcribed from runtime/src/mosaic.zig
//! (v76). The differential gate is the drift alarm: if mosaic.zig changes,
//! RG1 fails until this template is re-transcribed. That is the oracle
//! doctrine — the copy is PROVEN, not trusted.

use crate::opt::render::{LightKind, PrimKind, RenderManifest};

// ---------------------------------------------------------------------------
// generated_renderer.wgsl — the GPU consumer mirror
// ---------------------------------------------------------------------------

/// The wgpu consumer contract, specialized for this manifest: the SAME
/// fixed expression tree the emitted Zig module implements (reject ~8
/// flops, sphere solve ~45, glow ~12, the fused style kernel), evaluated
/// per pixel over the CSR walk lists. Validated by naga IN THE COMPILER
/// (a broken shader is a broken build). The in-tree differential gate
/// covers the Zig ABI path; a GPU host verifies its own evaluation against
/// the oracle render (lila_mosaic_render_tile) — the v74/v75 wgpu-leg
/// pattern.
pub fn emit_wgsl(m: &RenderManifest) -> String {
    let sphere = m.has(PrimKind::Sphere);
    let glow = m.has(PrimKind::Glow);
    let style = m.style.as_ref().filter(|s| s.emits_kernel());
    let has_lut = style.and_then(|s| s.ramp.as_ref()).is_some();
    let kinds: Vec<&str> = m.kinds.iter().map(|k| k.name()).collect();

    let mut o = String::with_capacity(24 * 1024);
    o.push_str(&format!(
r#"// ============================================================================
// generated_renderer.wgsl — opt::render {v} synthesis
// ============================================================================
// cart     : {cart}
// manifest : #{name}  hash {hash}
// kinds    : {kinds} (the declared classes — a foreign kind byte never
//            reaches the GPU; build rejects it loudly)
// style    : {style_desc}
//
// THE CONSUMER CONTRACT (the ABI-8 feed, mirrored): one compute invocation
// per pixel; walk the tile's CSR list (already near-to-far); reject, then
// solve the declared classes' closed forms; the fused style kernel runs on
// the winner; the additive glow composites last. Bindings:
//   0 uniform  Cam            w, h, ut, vt, camx, camy, camz, _pad
//   1 storage  array<vec4f>   hot rows (cx, cy, cz, rb) — 16 B/prim
//   2 storage  array<vec4f>   cold rows as 3x vec4: (qx,qy,qz,qw),
//                             (k0,k1,k2,k3), (z0,z1,kind|flags|token,rgba)
//                             — 48 B/prim
//   3 storage  array<f32>     prep rows, 19 f32/prim (76 B, f32-strided)
//   4 storage  array<u32>    bins counts WIDENED from u16 (the WGSL
//                             storage classes have no u16; the host copies
//                             the frame's CSR counts into a u32 staging
//                             buffer — ntx*nty entries, one small memcpy)
//   5 storage  array<u32>    bins offsets (ntx*nty + 1)
//   6 storage  array<u32>    bins flat WIDENED from u16 (marks entries,
//                             the same one-frame staging pattern)
//   7 storage  array<Hit>    out (read_write), row-major w*h
//
// GENERATED FILE — regenerate with: lilac render {cart} -o <dir>
// ============================================================================

struct Cam {{
    w: u32,
    h: u32,
    ut: f32,
    vt: f32,
    camx: f32,
    camy: f32,
    camz: f32,
    _pad: u32,
}}
@group(0) @binding(0) var<uniform> cam: Cam;

@group(0) @binding(1) var<storage, read> hot: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> cold: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read> prep: array<f32>;
@group(0) @binding(4) var<storage, read> bins_counts: array<u32>;
@group(0) @binding(5) var<storage, read> bins_offsets: array<u32>;
@group(0) @binding(6) var<storage, read> bins_flat: array<u32>;

struct Hit {{
    t: f32,
    id: u32,
    zq: u32,
    nx: f32,
    ny: f32,
    nz: f32,
    gr: f32,
    gg: f32,
    gb: f32,
    ga: f32,
}}
@group(0) @binding(7) var<storage, read_write> out_hits: array<Hit>;

const TILE = 32u;
const S_NEAR = 0.5;
const S_FAR = 50.0;
const ZQ_EPS = 2.5e-4;
const NO_HIT = 0xFFFFFFFFu;
const MISS = -3.0e38; // the Zig tree's -inf miss marker, as a finite const
const INF = 3.0e38;
const SKIP_R = 1.001;
const SKIP_A = 1.0e-4;

"#,
        v = crate::opt::render::EMITTER_VERSION,
        cart = m.cart,
        name = m.render_name,
        hash = m.hash_hex(),
        kinds = kinds.join("+"),
        style_desc = match style {
            None => "none (gr..ga = the additive glow accumulation)".to_string(),
            Some(st) => match &st.light {
                LightKind::Flat => format!(
                    "#{} flat{}",
                    st.name,
                    if st.fog.is_some() || st.quantize.is_some() {
                        " + the wave-3 nodes (unlit albedo)"
                    } else {
                        ""
                    }
                ),
                LightKind::Cel(ts) => format!(
                    "#{} cel {} ({} — squared + sign guard{}), baked sun, {}{}{}",
                    st.name,
                    if ts.len() == 1 { "2-band".to_string() } else { format!("{}-band", ts.len() + 1) },
                    ts.iter().map(|t| f32_lit(*t)).collect::<Vec<_>>().join(" "),
                    if ts.len() == 1 { String::new() } else { ", mid bands snap".to_string() },
                    if has_lut { "ramp LUT" } else { "linear lum" },
                    if st.fog.is_some() { " + fog" } else { "" },
                    if st.quantize.is_some() { " + quantize" } else { "" },
                ),
            },
        },
    ));
    if let Some(st) = style {
        if let LightKind::Cel(ts) = &st.light {
            if ts.len() == 1 {
                o.push_str(&format!(
"// S7: the baked sun (f64-normalized at synthesis, one f32 round)\nconst SUN_X: f32 = {};\nconst SUN_Y: f32 = {};\nconst SUN_Z: f32 = {};\n// S6: the squared threshold + the sign guard\nconst TAU: f32 = {};\nconst TAU_SQ: f32 = TAU * TAU;\n\n",
                    f32_lit_wgsl(st.sun[0]),
                    f32_lit_wgsl(st.sun[1]),
                    f32_lit_wgsl(st.sun[2]),
                    f32_lit_wgsl(st.tau),
                ));
            } else {
                // v79 multi-band: the CEL_T/CEL_TSQ const arrays (elementwise
                // comptime products, mirroring the Zig emission)
                let t_list = ts.iter().map(|t| f32_lit_wgsl(*t)).collect::<Vec<_>>().join(", ");
                let sq_list = ts
                    .iter()
                    .enumerate()
                    .map(|(i, _)| format!("CEL_T[{i}] * CEL_T[{i}]", i = i))
                    .collect::<Vec<_>>().join(", ");
                o.push_str(&format!(
"// S7: the baked sun (f64-normalized at synthesis, one f32 round)\nconst SUN_X: f32 = {};\nconst SUN_Y: f32 = {};\nconst SUN_Z: f32 = {};\n// S6 (v79 MULTI-BAND): the thresholds + their squared forms\nconst CEL_N: u32 = {}u;\nconst CEL_T = array<f32, {}>({});\nconst CEL_TSQ = array<f32, {}>({});\n\n",
                    f32_lit_wgsl(st.sun[0]),
                    f32_lit_wgsl(st.sun[1]),
                    f32_lit_wgsl(st.sun[2]),
                    ts.len(),
                    ts.len(),
                    t_list,
                    ts.len(),
                    sq_list,
                ));
            }
        }
        if let Some(f) = &st.fog {
            o.push_str(&format!(
"// S9 (v79): the fog blend (the winner's depth; the emission leg rides above)\nconst FOG_R: f32 = {};\nconst FOG_G: f32 = {};\nconst FOG_B: f32 = {};\nconst FOG_START: f32 = {};\nconst FOG_INV: f32 = {};\n\n",
                f32_lit_wgsl(f.r),
                f32_lit_wgsl(f.g),
                f32_lit_wgsl(f.b),
                f32_lit_wgsl(f.start),
                f32_lit_wgsl(f.inv),
            ));
        }
        if let Some(q) = st.quantize {
            o.push_str(&format!(
"// S10 (v79): the output posterize (gr..gb only; alpha never)\nconst QUANT_SCALE: f32 = {};\n\n",
                f32_lit_wgsl((q - 1) as f32),
            ));
        }
        if let Some(lut) = &st.ramp {
            o.push_str(&format!("// S8: the ramp LUT (exact v/255 entries, clamped lerp)\nconst RAMP_N = {}u;\n", lut.n));
            o.push_str(&wgsl_lut_array("RAMP_R", &lut.r));
            o.push_str(&wgsl_lut_array("RAMP_G", &lut.g));
            o.push_str(&wgsl_lut_array("RAMP_B", &lut.b));
            o.push_str("\n");
        }
    }
    o.push_str(WGSL_CORE_HEAD);
    if sphere {
        o.push_str(WGSL_SPHERE);
    }
    if glow {
        o.push_str(WGSL_GLOW);
    }
    o.push_str(&wgsl_main(m, sphere, glow, style.map(|s| (s, has_lut))));
    o
}

fn wgsl_lut_array(name: &str, vals: &[f32]) -> String {
    let mut s = format!("const {} = array<f32, {}>(\n", name, vals.len());
    for (i, v) in vals.iter().enumerate() {
        if i % 8 == 0 {
            s.push_str("    ");
        }
        s.push_str(&f32_lit_wgsl(*v));
        s.push_str(", ");
        if i % 8 == 7 {
            s.push('\n');
        }
    }
    if vals.len() % 8 != 0 {
        s.push('\n');
    }
    s.push_str(");\n");
    s
}

const WGSL_CORE_HEAD: &str = r#"// ---- the stable quadratic (the Kahan pairing; signbit-exact copysign) ----
struct Quad { has: bool, t0: f32, t1: f32 }

fn solve_quad(A: f32, h: f32, C: f32) -> Quad {
    if (A == 0.0) {
        if (h == 0.0) { return Quad(false, 0.0, 0.0); }
        let t = -C / (2.0 * h);
        return Quad(true, t, t);
    }
    let disc = h * h - A * C;
    if (disc < 0.0) { return Quad(false, 0.0, 0.0); }
    let s = sqrt(disc);
    // copysign(s, h) with the SIGN BIT (-0.0 must flip it)
    let cs = select(-s, s, (bitcast<u32>(h) & 0x80000000u) == 0u);
    let q = -(h + cs);
    if (q == 0.0) { return Quad(true, 0.0, 0.0); }
    let ta = q / A;
    let tb = C / q;
    return Quad(true, min(ta, tb), max(ta, tb));
}

fn load_prep(id: u32) -> vec4<f32> {
    // prep row 19 f32: ocx ocy ocz oc2 | rb2 t_base ident _ | lx ly lz ...
    let b = id * 19u;
    return vec4(prep[b + 0u], prep[b + 1u], prep[b + 2u], prep[b + 3u]);
}

fn load_prep2(id: u32) -> vec4<f32> {
    let b = id * 19u;
    return vec4(prep[b + 4u], prep[b + 5u], prep[b + 7u], prep[b + 8u]);
    // (rb2, t_base, lx, ly) — the +6 slot is ident/pad
}

"#;

const WGSL_SPHERE: &str = r#"// ---- the sphere archetype (S1: k = k0 = k1 = k2; S2/L4: identity rows) ----

fn trace_sphere(k: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    let A = k * dx * dx + k * dy * dy + k * dz * dz;
    let h = k * lx * dx + k * ly * dy + k * lz * dz;
    let C = k * lx * lx + k * ly * ly + k * lz * lz - 1.0;
    // the inside-interval law (A >= 0 for k > 0 — the two-nappe arm is dead;
    // the A == 0 half-line law kept verbatim)
    var lo = 0.0;
    var hi = 0.0;
    var ok = true;
    let rq = solve_quad(A, h, C);
    if (A == 0.0) {
        if (h == 0.0) {
            ok = C < 0.0;
            lo = -INF;
            hi = INF;
        } else {
            let tr = -C / (2.0 * h);
            if (h > 0.0) { lo = -INF; hi = tr; } else { lo = tr; hi = INF; }
        }
    } else if (!rq.has) {
        ok = false;
    } else {
        lo = rq.t0;
        hi = rq.t1;
    }
    if (!ok || lo > hi) { return MISS; }
    if (hi <= S_NEAR) { return MISS; }
    if (lo > S_NEAR) {
        if (lo > S_FAR) { return MISS; }
        return lo;
    }
    if (hi > S_FAR) { return MISS; }
    return hi;
}

fn sphere_normal(k: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32, t: f32) -> vec3<f32> {
    let hx = lx + t * dx;
    let hy = ly + t * dy;
    let hz = lz + t * dz;
    return normalize(vec3(k * hx, k * hy, k * hz));
}

"#;

const WGSL_GLOW: &str = r#"// ---- the glow kernel (the C1 compact polynomial, lane-wise verbatim) ----

struct GlowTerm { a: f32, r: f32, g: f32, b: f32, al: f32 }

fn glow_term(oc: vec3<f32>, d: vec3<f32>, inv_d2: f32, tca: f32, dmin2: f32, k1: f32, rgba: u32) -> GlowTerm {
    var tt = tca * inv_d2;
    var dd = dmin2;
    if (tt < S_NEAR) {
        tt = S_NEAR;
        let r = oc - tt * d;
        dd = dot(r, r);
    } else if (tt > S_FAR) {
        tt = S_FAR;
        let r = oc - tt * d;
        dd = dot(r, r);
    }
    var a = 1.0 - dd * k1;
    if (a < 0.0) { a = 0.0; }
    a = a * a;
    let cr = f32((rgba >> 24u) & 0xFFu) * (1.0 / 255.0);
    let cg = f32((rgba >> 16u) & 0xFFu) * (1.0 / 255.0);
    let cb = f32((rgba >> 8u) & 0xFFu) * (1.0 / 255.0);
    let ca = f32(rgba & 0xFFu) * (1.0 / 255.0);
    return GlowTerm(a, cr, cg, cb, ca);
}

"#;

fn wgsl_main(
    m: &RenderManifest,
    sphere: bool,
    glow: bool,
    style: Option<(&crate::opt::render::StyleIr, bool)>,
) -> String {
    let _ = m;
    let mut s = String::new();
    if let Some((_st, has_lut)) = style {
        if has_lut {
            s.push_str(
                r#"fn ramp_lookup_r(x: f32) -> f32 {
    let xc = clamp(x, 0.0, 1.0);
    let fi = xc * f32(RAMP_N - 1u);
    let i0 = min(u32(floor(fi)), RAMP_N - 2u);
    let fr = fi - f32(i0);
    let a = RAMP_R[i0];
    let b = RAMP_R[i0 + 1u];
    return a + (b - a) * fr;
}
fn ramp_lookup_g(x: f32) -> f32 {
    let xc = clamp(x, 0.0, 1.0);
    let fi = xc * f32(RAMP_N - 1u);
    let i0 = min(u32(floor(fi)), RAMP_N - 2u);
    let fr = fi - f32(i0);
    let a = RAMP_G[i0];
    let b = RAMP_G[i0 + 1u];
    return a + (b - a) * fr;
}
fn ramp_lookup_b(x: f32) -> f32 {
    let xc = clamp(x, 0.0, 1.0);
    let fi = xc * f32(RAMP_N - 1u);
    let i0 = min(u32(floor(fi)), RAMP_N - 2u);
    let fr = fi - f32(i0);
    let a = RAMP_B[i0];
    let b = RAMP_B[i0 + 1u];
    return a + (b - a) * fr;
}

"#,
            );
        }
    }
    s.push_str(
        r#"@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let w = cam.w;
    let h = cam.h;
    let px = gid.x;
    let py = gid.y;
    if (px >= w || py >= h) { return; }
    let ntx = (w + TILE - 1u) / TILE;
    let du = 2.0 * cam.ut / f32(w);
    let dv = 2.0 * cam.vt / f32(h);
    let u = -cam.ut + du * (f32(px) + 0.5);
    let v = cam.vt - dv * (f32(py) + 0.5);
    let d = vec3(u, v, 1.0);
    let d2 = u * u + v * v + 1.0;
    let inv_d2 = 1.0 / d2;
    let rcp_d = 1.0 / sqrt(d2);
    let tile = (py / TILE) * ntx + (px / TILE);
    let lo = bins_offsets[tile];
    let hi = lo + bins_counts[tile];

    var best_t = INF;
    var best_id = NO_HIT;
    var gr = 0.0;
    var gg = 0.0;
    var gb = 0.0;
    var ga = 0.0;

    for (var li = lo; li < hi; li = li + 1u) {
        let id = bins_flat[li];
        let p0 = load_prep(id);
        let oc = p0.xyz;
        let p1 = load_prep2(id);
        let t_base = p1.y;
        // v71 front-to-back skip (provably conservative)
        if (t_base * rcp_d > best_t * SKIP_R + SKIP_A) { continue; }
        // world-frame reject (exact vs the packed bound)
        let tca = dot(oc, d);
        let dmin2 = p0.w - tca * tca * inv_d2;
        if (dmin2 > p1.x) { continue; }
        let c1 = cold[id * 3u + 1u];
        let c2 = cold[id * 3u + 2u];
        let packed = bitcast<u32>(c2.z);
        let kind = packed & 0xFFu;
        let rgba = bitcast<u32>(c2.w);
"#,
    );
    if glow {
        s.push_str(
            r#"        if (kind == 7u) {
            // the emission field: additive, sort-free, id order
            let gt = glow_term(oc, d, inv_d2, tca, dmin2, c1.y, rgba);
            gr = gr + gt.a * gt.r;
            gg = gg + gt.a * gt.g;
            gb = gb + gt.a * gt.b;
            ga = ga + gt.a * gt.al;
            continue;
        }
"#,
        );
    }
    if sphere {
        s.push_str(
            r#"        // the sphere archetype: prep rows are identity (S2/L4) — the
        // local ray IS the world ray; k = k0 = k1 = k2 (S1)
        let k = c1.x;
        let l = vec3(p1.z, p1.w, prep[id * 19u + 10u]);
        let t = trace_sphere(k, l.x, l.y, l.z, u, v, 1.0);
        if (t > MISS * 0.5 && t < best_t) {
            best_t = t;
            best_id = id;
        }
"#,
        );
    }
    if sphere {
        s.push_str(
            r#"    }

    var hit = Hit(-1.0, NO_HIT, 0u, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    if (best_id != NO_HIT) {
        // the winner: re-trace the same tree (the G7 law), shade, style
        let c1 = cold[best_id * 3u + 1u];
        let p1 = load_prep2(best_id);
        let l = vec3(p1.z, p1.w, prep[best_id * 19u + 10u]);
        let t = trace_sphere(c1.x, l.x, l.y, l.z, u, v, 1.0);
        let n = sphere_normal(c1.x, l.x, l.y, l.z, u, v, 1.0, t);
        hit.t = best_t;
        hit.id = best_id;
        hit.zq = u32(floor(best_t / ZQ_EPS));
        hit.nx = n.x;
        hit.ny = n.y;
        hit.nz = n.z;
"#,
        );
    } else {
        // glow-only: no surface class — no winner can exist; the additive
        // glow IS the frame
        s.push_str(
            r#"    }

    var hit = Hit(-1.0, NO_HIT, 0u, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
"#,
        );
    }
    if sphere {
        match style {
            Some((st, has_lut)) => {
                let is_flat = matches!(st.light, LightKind::Flat);
                let is_multiband = match &st.light {
                    LightKind::Cel(ts) => ts.len() > 1,
                    LightKind::Flat => false,
                };
                // the WGSL lum law (mirrors the Zig kernel)
                let lum_decl = if is_flat {
                    "        // S6-flat: the unlit albedo (no light response; the ramp is inert)\n".to_string()
                } else if is_multiband {
                    let ts = match &st.light {
                        LightKind::Cel(ts) => ts,
                        LightKind::Flat => unreachable!(),
                    };
                    let mut chain = String::from("        if (nl > 0.0) {\n");
                    chain.push_str(&format!(
                        "            if (nl * nl >= CEL_TSQ[CEL_N - 1]) {{\n                lum_v = nl; // the TOP band stays continuous\n            }} else {{\n"
                    ));
                    for k in (0..ts.len() - 1).rev() {
                        let kw = if k == ts.len() - 2 { "if" } else { "else if" };
                        chain.push_str(&format!(
                            "                {kw} (nl * nl >= CEL_TSQ[{k}]) {{ lum_v = CEL_T[{k}]; }}\n",
                            kw = kw,
                            k = k
                        ));
                    }
                    chain.push_str("            }\n        }\n");
                    format!(
                        "        let nl = n.x * SUN_X + n.y * SUN_Y + n.z * SUN_Z;\n        // S6 (v79 multi-band): the descending chain behind the sign guard\n        var lum_v: f32 = 0.0;\n{chain}        let lum: f32 = lum_v;\n",
                        chain = chain
                    )
                } else {
                    "        let nl = n.x * SUN_X + n.y * SUN_Y + n.z * SUN_Z;\n        let lit = (nl > 0.0) && (nl * nl >= TAU_SQ);\n        let lum = select(0.0, nl, lit);\n".to_string()
                };
                let kr = if is_flat { "1.0".to_string() } else if has_lut { "ramp_lookup_r(lum)".to_string() } else { "lum".to_string() };
                let kg = if is_flat { "1.0".to_string() } else if has_lut { "ramp_lookup_g(lum)".to_string() } else { "lum".to_string() };
                let kb = if is_flat { "1.0".to_string() } else if has_lut { "ramp_lookup_b(lum)".to_string() } else { "lum".to_string() };
                // S9 fog + S10 quantize (mirror the Zig kernel's order)
                let fog_lines = if st.fog.is_some() {
                    "        let fog_f = clamp((best_t - FOG_START) * FOG_INV, 0.0, 1.0);\n        hit.gr = hit.gr + (FOG_R - hit.gr) * fog_f;\n        hit.gg = hit.gg + (FOG_G - hit.gg) * fog_f;\n        hit.gb = hit.gb + (FOG_B - hit.gb) * fog_f;\n".to_string()
                } else {
                    String::new()
                };
                let quant_lines = if st.quantize.is_some() {
                    "        hit.gr = round(hit.gr * QUANT_SCALE) / QUANT_SCALE;\n        hit.gg = round(hit.gg * QUANT_SCALE) / QUANT_SCALE;\n        hit.gb = round(hit.gb * QUANT_SCALE) / QUANT_SCALE;\n".to_string()
                } else {
                    String::new()
                };
                s.push_str(&format!(
                    r#"        // the fused style kernel (the STYLE plane — S6-S10; the Zig
        // kernel's mirror: style -> glow -> fog (the winner's depth) ->
        // the output quantize; the emission leg rides above the fog)
{lum_decl}        let rgba = bitcast<u32>(cold[best_id * 3u + 2u].w);
        let pr = f32((rgba >> 24u) & 0xFFu) * (1.0 / 255.0);
        let pg = f32((rgba >> 16u) & 0xFFu) * (1.0 / 255.0);
        let pb = f32((rgba >> 8u) & 0xFFu) * (1.0 / 255.0);
        let pa = f32(rgba & 0xFFu) * (1.0 / 255.0);
        hit.gr = {kr} * pr + gr;
        hit.gg = {kg} * pg + gg;
        hit.gb = {kb} * pb + gb;
        hit.ga = pa + ga;
{fog_lines}{quant_lines}"#,
                    lum_decl = lum_decl,
                    kr = kr,
                    kg = kg,
                    kb = kb,
                    fog_lines = fog_lines,
                    quant_lines = quant_lines,
                ));
            }
            None => {
                s.push_str(
                    r#"        hit.gr = gr;
        hit.gg = gg;
        hit.gb = gb;
        hit.ga = ga;
"#,
                );
            }
        }
        s.push_str(
            r#"    } else {
        hit.gr = gr;
        hit.gg = gg;
        hit.gb = gb;
        hit.ga = ga;
    }
    out_hits[py * w + px] = hit;
}
"#,
        );
    } else {
        // glow-only: the additive glow IS the frame
        s.push_str(
            r#"    hit.gr = gr;
    hit.gg = gg;
    hit.gb = gb;
    hit.ga = ga;
    out_hits[py * w + px] = hit;
}
"#,
        );
    }
    s
}

// ---------------------------------------------------------------------------
// render_manifest.json — the host contract, machine-readable
// ---------------------------------------------------------------------------

fn json_escape(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o
}

pub fn emit_manifest_json(m: &RenderManifest) -> String {
    let mut o = String::with_capacity(2048);
    o.push_str("{\n");
    o.push_str(&format!(
        "  \"emitter\": \"{}\",\n  \"cart\": \"{}\",\n  \"render\": \"{}\",\n  \"manifest_hash\": \"{}\",\n",
        crate::opt::render::EMITTER_VERSION,
        json_escape(&m.cart),
        json_escape(&m.render_name),
        m.hash_hex()
    ));
    o.push_str("  \"kinds\": [\n");
    for (i, slot) in m.slots.iter().enumerate() {
        // v80 §13: the routing columns flow from the Feature Manifest
        // (spec/render_spec.toml) via the generated registry — the host
        // contract and the spec can no longer disagree
        o.push_str(&format!(
            "    {{ \"kind\": \"{}\", \"wire_byte\": {}, \"solver\": \"{}\", \"wgsl_solver\": \"{}\", \"bin\": \"{}\", \"token\": \"{}\", \"slot\": \"{}\", \"capacity\": {} }}{}\n",
            slot.kind.name(),
            slot.kind.wire_byte(),
            slot.kind.zig_solver(),
            slot.kind.wgsl_solver(),
            slot.kind.bin_strategy(),
            match slot.kind.token_semantics() {
                crate::gen_spec_registry::TokenSemantics::HalfLengthQ8 => "half_length_q8",
                crate::gen_spec_registry::TokenSemantics::Ignored => "ignored",
            },
            json_escape(&slot.name),
            slot.capacity,
            if i + 1 < m.slots.len() { "," } else { "" }
        ));
    }
    o.push_str(&format!(
        "  ],\n  \"max_prims\": {},\n  \"tile\": {},\n  \"abi\": \"8 (drop-in for runtime/src/mosaic.zig; row strides spec 60 / hot 16 / cold 48 / prep 76 / hit 40 / stats 48, comptime-pinned; LILA_MOSAIC_MAX_PRIMS=2048 stays the ABI ceiling)\",\n",
        m.max_prims, m.tile
    ));
    match &m.style {
        None => o.push_str("  \"style\": null,\n"),
        Some(st) => {
            o.push_str(&format!(
                "  \"style\": {{\n    \"name\": \"{}\",\n    \"light\": \"{}\",\n",
                json_escape(&st.name),
                match &st.light {
                    LightKind::Flat => "flat".to_string(),
                    LightKind::Cel(ts) => {
                        if ts.len() == 1 { "cel".to_string() } else { format!("cel-{}band", ts.len() + 1) }
                    }
                }
            ));
            if let LightKind::Cel(ts) = &st.light {
                o.push_str(&format!(
                    "    \"tau\": {},\n    \"tau_bits\": \"{:#010x}\",\n    \"bands\": {},\n    \"thresholds\": [{}],\n    \"band_law\": \"lum = 0 below t0; t_k in band k (mid bands snap); nl in the top band (the 2-band law is N=1); squared tests + the nl > 0 sign guard\",\n",
                    f32_lit(st.tau),
                    st.tau.to_bits(),
                    ts.len(),
                    ts.iter().map(|t| f32_lit(*t)).collect::<Vec<_>>().join(", ")
                ));
            }
            o.push_str(&format!(
                "    \"sun\": [{}, {}, {}],\n    \"sun_note\": \"integer declaration, f64-normalized, rounded once to f32\",\n",
                f32_lit(st.sun[0]),
                f32_lit(st.sun[1]),
                f32_lit(st.sun[2])
            ));
            if let Some(f) = &st.fog {
                o.push_str(&format!(
                    "    \"fog\": {{ \"r\": {}, \"g\": {}, \"b\": {}, \"start\": {}, \"end\": {}, \"inv\": {}, \"law\": \"f = clamp((t - start) * inv, 0, 1) blends the WINNER's whole color (style + glow); the no-winner emission branch is unfogged (no single depth)\" }},\n",
                    f32_lit(f.r),
                    f32_lit(f.g),
                    f32_lit(f.b),
                    f32_lit(f.start),
                    f32_lit(f.end),
                    f32_lit(f.inv)
                ));
            }
            if let Some(q) = st.quantize {
                o.push_str(&format!(
                    "    \"quantize\": {{ \"levels\": {}, \"law\": \"gr/gg/gb -> round(c * (levels-1)) / (levels-1), the LAST kernel step (after fog); alpha never (coverage)\" }},\n",
                    q
                ));
            }
            match &st.ramp {
                None => o.push_str("    \"ramp\": null\n"),
                Some(lut) => o.push_str(&format!(
                    "    \"ramp\": {{ \"lut_n\": {} }}\n",
                    lut.n
                )),
            }
            o.push_str("  },\n");
        }
    }
    let channels = if m.style.as_ref().map(|s| s.emits_kernel()).unwrap_or(false) {
        "fused: gr..ga = quantize(fog(ramp(cel(nl)) * prim_rgb + glow)) [+ alpha = prim_a + glow_a, unquantized; fog = the winner's depth blend]; the no-winner emission branch is unfogged but quantized (RG3/RG3w3 tolerance)"
    } else {
        "legacy glow accumulation, bit-identical to generic (RG4)"
    };
    o.push_str(&format!(
        "  \"equivalence\": {{\n    \"geometry\": \"byte-identical to mosaic.zig on normalized specs (L4: sphere quats ignored; gate RG1; v78: all cameras, binning camera-relative in BOTH modules)\",\n    \"bins\": \"conservative superset of the TRUE silhouette — the exact projected-conic bound, one sqrt + one division per axis, zero transcendentals (gate RG2 brute-force ray battery)\",\n    \"channels\": \"{channels}\",\n    \"cache_key_covers\": \"render block + style block + emitter version (never gameplay code)\"\n  }},\n",
        channels = json_escape(channels)
    ));
    o.push_str("  \"specializations\": [\"S1 k-collapse\", \"S2 rotation-normalization\", \"S4 exact-conic-bound (camera-relative)\", \"S5 kind-narrowing\", \"S6 cel-squared (multi-band: the descending chain)\", \"S7 baked-sun\", \"S8 ramp-LUT\", \"S9 fog-blend\", \"S10 output-quantize\"],\n");
    o.push_str("  \"gate\": \"runtime/src/test_render_gen.zig via scripts/render_gate.sh\"\n");
    o.push_str("}\n");
    o
}


// ---------------- small helpers ----------------

fn f32_lit(x: f32) -> String {
    // Rust's Display for f32 is the shortest string that round-trips; Zig's
    // decimal literal parsing is correctly rounded — the emitted constant is
    // bit-identical to the synthesized value.
    format!("{}", x)
}

/// WGSL-safe f32 literal: naga types a bare `4` as i32 (declared-type
/// mismatch on consts), so every round value gets an explicit `.0` (the
/// bits are unchanged — 4.0 IS the f32; only the spelling differs).
fn f32_lit_wgsl(x: f32) -> String {
    let s = f32_lit(x);
    if s.contains('.') || s.contains('e') || s.contains('E') {
        s
    } else {
        format!("{}.0", s)
    }
}

/// `kind_byte != 0 and kind_byte != 7` — the manifest's declared wire bytes.
fn kind_guard(kinds: &[PrimKind]) -> String {
    kinds
        .iter()
        .map(|k| format!("kind_byte != {}", k.wire_byte()))
        .collect::<Vec<_>>()
        .join(" and ")
}

fn lut_array(name: &str, vals: &[f32]) -> String {
    let mut s = format!("const {} = [_]f32{{", name);
    for (i, v) in vals.iter().enumerate() {
        if i % 8 == 0 {
            s.push_str("\n    ");
        }
        s.push_str(&f32_lit(*v));
        s.push_str(", ");
    }
    s.push_str("\n};\n");
    s
}

// ---------------- the Zig module ----------------

pub fn emit_zig(m: &RenderManifest) -> String {
    let sphere = m.has(PrimKind::Sphere);
    let glow = m.has(PrimKind::Glow);
    let capsule = m.has(PrimKind::Capsule);
    let boxk = m.has(PrimKind::Box);
    let style_kernel = m.style.as_ref().map(|s| s.emits_kernel()).unwrap_or(false);

    let mut o = String::with_capacity(96 * 1024);
    o.push_str(&zig_header(m));
    o.push_str(&zig_consts(m));
    o.push_str(ZIG_TYPES);
    o.push_str(&zig_build_table(m, sphere, glow, capsule, boxk));
    o.push_str(&zig_prep(sphere, glow, capsule, boxk));
    o.push_str(ZIG_QUAD);
    o.push_str(&zig_trace_prim(sphere, glow, capsule, boxk));
    o.push_str(ZIG_PROBES);
    o.push_str(&zig_shade_normal(sphere, glow, capsule, boxk));
    o.push_str(ZIG_HIT);
    o.push_str(ZIG_BINS_COMMON);
    o.push_str(&zig_bin_prim(capsule, boxk));
    o.push_str(ZIG_PLAN);
    o.push_str(ZIG_VEC_COMMON);
    if capsule {
        o.push_str(ZIG_VEC_CAPSULE);
    }
    if boxk {
        o.push_str(ZIG_VEC_BOX);
    }
    o.push_str(&zig_solid_trace_vec_sphere(sphere));
    if style_kernel {
        o.push_str(&zig_style_consts(m));
    }
    o.push_str(&zig_vec_core(m, sphere, glow, capsule, boxk, style_kernel));
    o
}

fn zig_header(m: &RenderManifest) -> String {
    let kinds: Vec<&str> = m.kinds.iter().map(|k| k.name()).collect();
    let style_line = match &m.style {
        None => "//! style    : none — gr..ga are the legacy glow accumulation (bit-identical)".to_string(),
        Some(st) => match &st.light {
            LightKind::Flat => format!(
                "//! style    : #{} flat{}",
                st.name,
                if st.fog.is_some() || st.quantize.is_some() {
                    " — the unlit albedo under the wave-3 nodes"
                } else {
                    " — no style kernel (the fallback contract)"
                }
            ),
            LightKind::Cel(ts) => format!(
                "//! style    : #{} cel {} {} (squared tests + sign guard), baked sun, {}{}{}",
                st.name,
                if ts.len() == 1 { "2-band".to_string() } else { format!("{}-band", ts.len() + 1) },
                ts.iter().map(|t| f32_lit(*t)).collect::<Vec<_>>().join(" "),
                match &st.ramp {
                    Some(l) => format!("{}-entry ramp LUT", l.n),
                    None => "linear lum".to_string(),
                },
                if st.fog.is_some() { " + fog" } else { "" },
                if st.quantize.is_some() { " + quantize" } else { "" },
            ),
        },
    };
    format!(
r#"//! ============================================================================
//! generated_renderer.zig — opt::render {crate_v} synthesis
//! ============================================================================
//! cart      : {cart}
//! manifest  : #{render_name}  hash {hash}
//! kinds     : {kinds} (a kind byte outside the declared set is a BadSpec at
//!             build — the manifest IS the contract, RG5)
{style_line}
//! plane     : {max_prims} prims (the bridge statics size by MOSAIC_MAX_PRIMS;
//!             lila.h's 2048 stays the ABI ceiling)
//!
//! ABI       : drop-in replacement for runtime/src/mosaic.zig. lila_mosaic.zig
//!             imports THIS file as `mosaic`; lila_c.zig / wasm.zig and every
//!             host stay untouched. Every extern row is comptime-pinned; the
//!             gate cross-pins the sizes against mosaic.zig (RG6).
//!
//! THE LAWS THIS MODULE IS SPECIALIZED UNDER (docs/OPT_RENDER.md section 0):
//!   L1 same-tree substitution — the sphere's k0 = k1 = k2 (buildTable
//!      computes 1/(a*a) three times, identical bits); ONE value feeds the
//!      verbatim generic tree. No reassociation, no factoring.
//!   L2 dead-branch elimination — the kind arms outside the manifest never
//!      exist; the A < 0 two-nappe law never exists in the vectorized
//!      sphere solve (A = k*(dx^2+dy^2+dz^2) >= 0; NaN A keeps the generic
//!      behavior because a NaN compare is false, which IS the not-taken
//!      arm the specialization hardcodes).
//!   L3 identity-op elimination — the sphere archetype's prep rows are
//!      EXACTLY identity, so the loop's ident fast path always fires.
//!   L4 equivalence-class normalization — a sphere's quaternion cannot
//!      change its geometry (a == b == c); prep stores identity rows and
//!      l = -oc. The gate pins equality against generic-mosaic-fed-the-
//!      same-spec-with-identity-quat.
//!   The binning exemption — the synthesized exact-conic bound (v78: ONE
//!      sqrt + ONE division per axis, camera-relative; the generic tangent
//!      cone costs asin+atan2+tan per axis) is conservative — an added
//!      visit is rejected by the exact bounding-sphere reject or
//!      contributes exactly 0 to the glow sums, so outputs stay
//!      byte-identical (RG1) while bins are pinned by the coverage
//!      battery (RG2) against brute-force ray truth.
//!
//! THE STYLE PLANE: {channel_note}
//!
//! GENERATED FILE — do not edit. Regenerate: lilac render {cart} -o <dir>
//! Gate: runtime/src/test_render_gen.zig via scripts/render_gate.sh
const std = @import("std");

"#,
        crate_v = crate::opt::render::EMITTER_VERSION,
        cart = m.cart,
        render_name = m.render_name,
        hash = m.hash_hex(),
        kinds = kinds.join("+"),
        style_line = style_line,
        max_prims = m.max_prims,
        channel_note = if m.style.as_ref().map(|s| s.emits_kernel()).unwrap_or(false) {
            "gr..ga carry the FUSED final color (style(winner) + additive glow) — different bits BY DESIGN, pinned by RG3's independent reference."
        } else {
            "gr..ga are the legacy glow accumulation — bit-identical to generic (RG4)."
        },
    )
}

fn zig_consts(m: &RenderManifest) -> String {
    format!(
r#"// ---------------- constants (the ABI plane) ----------------

/// the manifest's plane cap. The bridge's statics size by this symbol
/// (lila_mosaic.zig: hot/cold/prep/order/ranges/list_scratch) — a 320-prim
/// game carries 320-prim statics, not 2048. lila.h's LILA_MOSAIC_MAX_PRIMS
/// (2048) stays the ABI CEILING: a host over-feeding the declared plane is
/// answered ERR_BAD_COUNT, loudly (the manifest is the contract).
pub const MOSAIC_MAX_PRIMS: u32 = {max_prims};
pub const MOSAIC_MAX_LIST: u32 = MOSAIC_MAX_PRIMS;
/// ABI-pinned (lila.h LILA_MOSAIC_TILE; per-game tiling is roadmap wave 3)
pub const MOSAIC_TILE: u32 = {tile};
pub const MOSAIC_S_NEAR: f32 = 0.5;
pub const MOSAIC_S_FAR: f32 = 50.0;
pub const MOSAIC_EPS: f32 = 2.5e-4; // 0.25 mm — the z quantization step
pub const MOSAIC_BIN_SLACK: f32 = 1.001;
pub const MOSAIC_SKIP_R: f32 = 1.001;
pub const MOSAIC_SKIP_A: f32 = 1.0e-4;

pub fn tilesX(w: u32) u32 {{
    return (w + MOSAIC_TILE - 1) / MOSAIC_TILE;
}}
pub fn tilesY(h: u32) u32 {{
    return (h + MOSAIC_TILE - 1) / MOSAIC_TILE;
}}

"#,
        max_prims = m.max_prims,
        tile = m.tile,
    )
}

/// The row types — VERBATIM from mosaic.zig (the ABI-8 layouts; the comptime
/// pins are the RG6 cross-check surface).
const ZIG_TYPES: &str = r#"// ---------------- the primitive table (load-time, immutable, SoA) ----------------

pub const Kind = enum(u8) {
    ellipsoid = 0,
    cylinder = 1,
    cone = 2,
    paraboloid = 3,
    hyperboloid = 4,
    box = 5,
    disc = 6,
    glow = 7,
    capsule = 8,
};

/// Everything the per-pixel reject and the binning read (16 B).
pub const HotRow = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    rb: f32, // bounding-sphere radius (computed at pack — callers cannot lie)
};

comptime {
    if (@sizeOf(HotRow) != 16) @compileError("HotRow must be 16 bytes (ABI-stable: lila.h promises LILA_MOSAIC_HOT_STRIDE=16)");
}

/// The formula's own coefficients (48 B). Local frame: +z is the kind's
/// axis; q rotates local->world (unit quaternion, normalized at pack).
/// THE MANIFEST'S CLASSES: only the declared kinds can ever be resident
/// (buildTable enforces it); the other kind codes stay ABI-documented.
pub const ColdRow = extern struct {
    qx: f32,
    qy: f32,
    qz: f32,
    qw: f32,
    k0: f32,
    k1: f32,
    k2: f32,
    k3: f32,
    z0: f32,
    z1: f32,
    kind: Kind,
    flags: u8 = 0, // reserved (bit0: emissive hint — glow implies it)
    token: u16 = 0, // shading payload (host contract)
    rgba: u32 = 0xFFFFFFFF,
};

comptime {
    if (@sizeOf(ColdRow) != 48) @compileError("ColdRow must be 48 bytes (ABI-stable: lila.h promises LILA_MOSAIC_COLD_STRIDE=48)");
}

pub const PrimTable = struct {
    hot: []const HotRow,
    cold: []const ColdRow,

    pub fn count(self: *const PrimTable) u32 {
        return @intCast(self.hot.len);
    }
};

/// The author-side input; buildTable validates, normalizes, computes rb.
pub const PrimSpec = extern struct {
    cx: f32 = 0,
    cy: f32 = 0,
    cz: f32 = 0,
    qx: f32 = 0,
    qy: f32 = 0,
    qz: f32 = 0,
    qw: f32 = 1,
    a: f32 = 1,
    b: f32 = 1,
    c: f32 = 1,
    r1: f32 = 0,
    z0: f32 = -1,
    z1: f32 = 1,
    kind: Kind = .ellipsoid,
    token: u16 = 0,
    rgba: u32 = 0xFFFFFFFF,
};

comptime {
    if (@sizeOf(PrimSpec) != 60) @compileError("PrimSpec must be 60 bytes (ABI-stable: lila.h promises LILA_MOSAIC_SPEC_STRIDE=60)");
}

pub const PackError = error{ CountMismatch, BadSpec };

"#;

fn zig_build_table(m: &RenderManifest, sphere: bool, glow: bool, capsule: bool, boxk: bool) -> String {
    let guard = kind_guard(&m.kinds);
    let mut arms = String::new();
    if sphere {
        arms.push_str(
r#"            0 => { // the SPHERE archetype: the manifest declares a == b == c
                // (the L4 equivalence class) — a squashed ellipsoid is a
                // LOUD BadSpec, never a silently-wrong render
                if (p.a != p.b or p.b != p.c) return error.BadSpec;
                // S1 (L1 same-tree substitution): the generic computes
                // 1/(a*a), 1/(b*b), 1/(c*c) — identical bits under
                // a == b == c — so ONE value feeds all three slots
                const k = 1.0 / (p.a * p.a);
                k0 = k;
                k1 = k;
                k2 = k;
                // v71.1: the TIGHT bound — max(a,b,c) (verbatim: same
                // expression, same bits, even though a == b == c makes
                // it p.a)
                rb = @max(p.a, @max(p.b, p.c));
            },
"#,
        );
    }
    if glow {
        arms.push_str(
r#"            7 => { // glow: a = sigma (falloff), support radius R rides c
                // (the generic validation verbatim)
                if (!(p.c > 0)) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a); // 1/sigma^2
                k1 = 1.0 / (p.c * p.c); // 1/R^2
                rb = p.c; // support radius IS the bound (compact kernel)
            },
"#,
        );
    }
    if capsule {
        arms.push_str(
r#"            8 => { // CAPSULE (the spherocylinder): CIRCULAR cross-section
                // only — the caps are spheres exactly because a == b; an
                // elliptical capsule is a quartic stadium (the generic's
                // loud law, verbatim)
                if (p.a != p.b) return error.BadSpec;
                if (p.z1 < p.z0) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a);
                // the tight bounding sphere: max |p| over the capsule =
                // max end-center distance + a (the capsule is the segment
                // dilated by the ball; the far end's far pole wins)
                rb = @max(@abs(p.z0), @abs(p.z1)) + p.a;
            },
"#,
        );
    }
    if boxk {
        arms.push_str(
r#"            5 => { // BOX: reciprocal half extents (the unit-cube trick)
                k0 = 1.0 / p.a;
                k1 = 1.0 / p.b;
                k2 = 1.0 / p.c;
                rb = @sqrt(p.a * p.a + p.b * p.b + p.c * p.c);
            },
"#,
        );
    }
    let k_decl = format!(
        "        var k0: f32 = 0;\n        {} k1: f32 = 0;\n        {} k2: f32 = 0;\n        const k3: f32 = 0;",
        if glow || boxk { "var" } else { "const" },
        if sphere || boxk { "var" } else { "const" },
    );
    format!(
r#"/// Validate + pack a spec table into the SoA rows — the generic contract
/// (same accept/reject on the same rows) PLUS the manifest's loud classes:
/// a kind byte outside the declared set, or an a != b != c row under the
/// sphere archetype (or a != b under capsule), is a BadSpec that names its
/// row through the bridge's badRow(). The bounding radius is COMPUTED here
/// (callers cannot lie). Wave 2: the capsule/box arms are the generic
/// buildTable's math VERBATIM (same expressions, same bits).
pub fn buildTable(
    spec: []const PrimSpec,
    hot: []HotRow,
    cold: []ColdRow,
) PackError!void {{
    if (spec.len != hot.len or spec.len != cold.len) return error.CountMismatch;
    for (spec, hot, cold) |p, *h, *cl| {{
        if (!(p.a > 0 and p.b > 0 and p.c > 0)) return error.BadSpec;
        // the wire's kind byte is FOREIGN DATA (the v75 lesson): read the
        // RAW byte first, answer loudly, never trap. THE MANIFEST IS THE
        // CONTRACT — only this game's declared classes build here.
        const row_bytes: [*]const u8 = @ptrCast(&p);
        const kind_byte = row_bytes[@offsetOf(PrimSpec, "kind")];
        if ({guard}) return error.BadSpec;
        const is_glow = kind_byte == 7;
        // normalize the orientation (a zero quat is a BadSpec, loudly)
        const ql = @sqrt(p.qx * p.qx + p.qy * p.qy + p.qz * p.qz + p.qw * p.qw);
        if (!(ql > 0)) return error.BadSpec;
        const qx = p.qx / ql;
        const qy = p.qy / ql;
        const qz = p.qz / ql;
        const qw = p.qw / ql;

        {k_decl}
        const z0 = p.z0;
        const z1 = p.z1;
        var rb: f32 = 0;

        switch (kind_byte) {{
{arms}
            else => unreachable, // the guard above rejected every foreign byte
        }}

        h.* = .{{ .cx = p.cx, .cy = p.cy, .cz = p.cz, .rb = rb }};
        cl.* = .{{
            .qx = qx,
            .qy = qy,
            .qz = qz,
            .qw = qw,
            .k0 = k0,
            .k1 = k1,
            .k2 = k2,
            .k3 = k3,
            .z0 = z0,
            .z1 = z1,
            .kind = @enumFromInt(kind_byte),
            .flags = if (is_glow) 1 else 0,
            .token = p.token,
            .rgba = p.rgba,
        }};
    }}
}}

"#,
        guard = guard,
        k_decl = k_decl,
        arms = arms,
    )
}

fn zig_prep(sphere: bool, glow: bool, capsule: bool, boxk: bool) -> String {
    // The per-row prep body. THREE SHAPES (the oracle's prepFrame math):
    //   identity — the sphere's L4 specialization
    //   solid    — the generic rotation rows VERBATIM (capsule/box)
    //   glow     — the generic rows + the never-skip t_base sentinel
    // Single-shape manifests inline the body; mixed manifests dispatch on
    // the row's kind (prep runs once per prim per FRAME — a branch there is
    // noise, unlike the per-visit loop).
    let identity_arm = r#"            const nx = -ocx;
            const ny = -ocy;
            const nz = -ocz;
            out[i] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = h.rb * h.rb,
                .t_base = @sqrt(oc2) - h.rb,
                .ident = 1,
                .lx = 1.0 * nx + 0.0 * ny + 0.0 * nz,
                .ly = 0.0 * nx + 1.0 * ny + 0.0 * nz,
                .lz = 0.0 * nx + 0.0 * ny + 1.0 * nz,
                .r0x = 1.0,
                .r0y = 0.0,
                .r0z = 0.0,
                .r1x = 0.0,
                .r1y = 1.0,
                .r1z = 0.0,
                .r2x = 0.0,
                .r2y = 0.0,
                .r2z = 1.0,
            };"#;
    let solid_arm = r#"            const xx = cl.qx * cl.qx;
            const yy = cl.qy * cl.qy;
            const zz = cl.qz * cl.qz;
            const xy = cl.qx * cl.qy;
            const xz = cl.qx * cl.qz;
            const yz = cl.qy * cl.qz;
            const wx = cl.qw * cl.qx;
            const wy = cl.qw * cl.qy;
            const wz = cl.qw * cl.qz;
            const r0x = 1.0 - 2.0 * (yy + zz);
            const r0y = 2.0 * (xy + wz);
            const r0z = 2.0 * (xz - wy);
            const r1x = 2.0 * (xy - wz);
            const r1y = 1.0 - 2.0 * (xx + zz);
            const r1z = 2.0 * (yz + wx);
            const r2x = 2.0 * (xz + wy);
            const r2y = 2.0 * (yz - wx);
            const r2z = 1.0 - 2.0 * (xx + yy);
            const nx = -ocx;
            const ny = -ocy;
            const nz = -ocz;
            const ident: u8 = if (r0x == 1.0 and r0y == 0.0 and r0z == 0.0 and
                r1x == 0.0 and r1y == 1.0 and r1z == 0.0 and
                r2x == 0.0 and r2y == 0.0 and r2z == 1.0) 1 else 0;
            out[i] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = h.rb * h.rb,
                .t_base = @sqrt(oc2) - h.rb,
                .ident = ident,
                .lx = r0x * nx + r0y * ny + r0z * nz,
                .ly = r1x * nx + r1y * ny + r1z * nz,
                .lz = r2x * nx + r2y * ny + r2z * nz,
                .r0x = r0x,
                .r0y = r0y,
                .r0z = r0z,
                .r1x = r1x,
                .r1y = r1y,
                .r1z = r1z,
                .r2x = r2x,
                .r2y = r2y,
                .r2z = r2z,
            };"#;
    let glow_arm = r#"            const xx = cl.qx * cl.qx;
            const yy = cl.qy * cl.qy;
            const zz = cl.qz * cl.qz;
            const xy = cl.qx * cl.qy;
            const xz = cl.qx * cl.qz;
            const yz = cl.qy * cl.qz;
            const wx = cl.qw * cl.qx;
            const wy = cl.qw * cl.qy;
            const wz = cl.qw * cl.qz;
            const r0x = 1.0 - 2.0 * (yy + zz);
            const r0y = 2.0 * (xy + wz);
            const r0z = 2.0 * (xz - wy);
            const r1x = 2.0 * (xy - wz);
            const r1y = 1.0 - 2.0 * (xx + zz);
            const r1z = 2.0 * (yz + wx);
            const r2x = 2.0 * (xz + wy);
            const r2y = 2.0 * (yz - wx);
            const r2z = 1.0 - 2.0 * (xx + yy);
            const nx = -ocx;
            const ny = -ocy;
            const nz = -ocz;
            out[i] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = h.rb * h.rb,
                .t_base = -1.0e30, // emission is additive — never skippable
                .ident = 0,
                .lx = r0x * nx + r0y * ny + r0z * nz,
                .ly = r1x * nx + r1y * ny + r1z * nz,
                .lz = r2x * nx + r2y * ny + r2z * nz,
                .r0x = r0x,
                .r0y = r0y,
                .r0z = r0z,
                .r1x = r1x,
                .r1y = r1y,
                .r1z = r1z,
                .r2x = r2x,
                .r2y = r2y,
                .r2z = r2z,
            };"#;

    let sphere_only = sphere && !glow && !capsule && !boxk;
    let glow_only = glow && !sphere && !capsule && !boxk;
    let needs_cl = !sphere_only;
    let cl_decl = if needs_cl { "        const cl = &tab.cold[i];\n" } else { "" };

    let body = if sphere_only {
        "// S2 / L4 (the sphere archetype): a == b == c makes the trace\n        // rotation-invariant, so prep stores the identity the geometry\n        // provably reduces to (bit-identical to the generic quat math on\n        // identity quats under strict IEEE — the L4 proof).\n        ".to_string()
            + &identity_arm.replace("            ", "        ")
    } else if glow_only {
        "// glow rows: the generic math VERBATIM (the never-skip sentinel).\n        ".to_string()
            + &glow_arm.replace("            ", "        ")
    } else {
        let mut sw = String::from("        // per-kind shapes (the oracle's prepFrame math, verbatim per arm):\n        switch (cl.kind) {\n");
        if glow {
            sw.push_str("            .glow => {\n");
            sw.push_str(&glow_arm);
            sw.push_str("\n            },\n");
        }
        if sphere {
            sw.push_str("            .ellipsoid => {\n");
            sw.push_str(&identity_arm);
            sw.push_str("\n            },\n");
        }
        if capsule || boxk {
            sw.push_str("            else => { // the oriented solids (capsule/box keep their rotation)\n");
            sw.push_str(&solid_arm);
            sw.push_str("\n            },\n");
        } else {
            sw.push_str("            else => unreachable, // a foreign resident kind cannot be resident\n");
        }
        sw.push_str("        }");
        sw
    };

    format!(
r#"// ---------------- camera + per-frame prep ----------------

/// Pinhole camera, the AWF convention kept: rays d = (u, v, 1), so the ray
/// parameter IS view depth. ut/vt = tan(fov/2) horizontally/vertically.
pub const Camera = struct {{
    w: u32,
    h: u32,
    ut: f32,
    vt: f32,
}};

/// Per-prim per-frame constants (76 B, ABI-pinned). ONE buffer for the whole
/// frame; nothing in the module owns memory.
pub const Prep = extern struct {{
    ocx: f32,
    ocy: f32,
    ocz: f32,
    oc2: f32,
    rb2: f32,
    t_base: f32,
    ident: u8,
    _pad: [3]u8 = .{{ 0, 0, 0 }},
    lx: f32,
    ly: f32,
    lz: f32,
    r0x: f32,
    r0y: f32,
    r0z: f32,
    r1x: f32,
    r1y: f32,
    r1z: f32,
    r2x: f32,
    r2y: f32,
    r2z: f32,
}};

comptime {{
    if (@sizeOf(Prep) != 76) @compileError("Prep must be 76 bytes (ABI-stable: lila.h promises LILA_MOSAIC_PREP_STRIDE=76)");
}}

/// Fill the prep buffer for one frame (one call, P rows). cam_pos is the
/// pinhole origin in world space. v78: the row shapes dispatch on the
/// manifest's declared kinds (sphere = the L4 identity; capsule/box = the
/// generic rotation rows verbatim; glow = the never-skip sentinel).
pub fn prepFrame(tab: *const PrimTable, cam_pos: [3]f32, out: []Prep) void {{
    const n = tab.count();
    var i: u32 = 0;
    while (i < n) : (i += 1) {{
        const h = &tab.hot[i];
{cl_decl}        const ocx = h.cx - cam_pos[0];
        const ocy = h.cy - cam_pos[1];
        const ocz = h.cz - cam_pos[2];
        const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
{body}
    }}
}}

"#,
        cl_decl = cl_decl,
        body = body,
    )
}

const ZIG_QUAD: &str = r#"// ---------------- the stable quadratic ----------------

/// Solve A t^2 + 2h t + C = 0. Returns false when there is no real root.
/// The stable pairing (Kahan): q = -(h + copysign(sqrt(disc), h)) avoids
/// the catastrophic cancellation of the naive (-h +- s)/A form when the
/// roots have very different magnitudes (near-tangent rays).
/// Roots are returned SORTED (min, max).
inline fn solveQuad(A: f32, h: f32, C: f32, out: *[2]f32) bool {
    if (A == 0.0) {
        if (h == 0.0) return false;
        const t = -C / (2.0 * h);
        out[0] = t;
        out[1] = t;
        return true;
    }
    const disc = h * h - A * C;
    if (disc < 0.0) return false;
    const s = @sqrt(disc);
    const q = -(h + std.math.copysign(s, h));
    if (q == 0.0) {
        out[0] = 0.0;
        out[1] = 0.0;
        return true;
    }
    const t1 = q / A;
    const t2 = C / q;
    out[0] = @min(t1, t2);
    out[1] = @max(t1, t2);
    return true;
}

inline fn zSlab(
    oz: f32,
    dz: f32,
    z0: f32,
    z1: f32,
) ?Slab {
    if (dz == 0.0) {
        if (oz < z0 or oz > z1) return null;
        return .{ .lo = -std.math.inf(f32), .hi = std.math.inf(f32), .dlo = .slab_z0, .dhi = .slab_z1 };
    }
    // ONE reciprocal for both planes (v70 phase-1: divisions were the
    // measured hotspot; x*(1/d) is a different-but-fixed rounding than
    // x/d, deterministic everywhere, and the oracle tolerance covers it)
    const rcp = 1.0 / dz;
    const ta = (z0 - oz) * rcp; // t of the z0 plane
    const tb = (z1 - oz) * rcp; // t of the z1 plane
    if (ta <= tb) {
        return .{ .lo = ta, .hi = tb, .dlo = .slab_z0, .dhi = .slab_z1 };
    }
    return .{ .lo = tb, .hi = ta, .dlo = .slab_z1, .dhi = .slab_z0 };
}

const Detail = enum(u8) {
    quadric = 0,
    slab_z0 = 1,
    slab_z1 = 2,
    box_neg_x = 3,
    box_pos_x = 4,
    box_neg_y = 5,
    box_pos_y = 6,
    box_neg_z = 7,
    box_pos_z = 8,
    cap_z0 = 9,
    cap_z1 = 10,
};

pub const DetailPub = Detail;
pub const TracePub = Trace;

const Trace = struct { t: f32, detail: Detail };

const Slab = struct { lo: f32, hi: f32, dlo: Detail, dhi: Detail };

const INF: f32 = std.math.inf(f32);

const QuadIv = struct { n: u2 = 0, seg: [2]QSeg = .{ .{ .lo = 0, .hi = 0 }, .{ .lo = 0, .hi = 0 } } };
const QSeg = struct { lo: f32, hi: f32 };

inline fn quadInside(
    A: f32,
    h: f32,
    C: f32,
    has_roots: bool,
    r0: f32,
    r1: f32,
) QuadIv {
    var out = QuadIv{};
    if (A == 0.0) {
        if (h == 0.0) {
            if (C < 0.0) {
                out.n = 1;
                out.seg[0] = .{ .lo = -INF, .hi = INF };
            }
            return out;
        }
        const tr = -C / (2.0 * h);
        out.n = 1;
        if (h > 0.0) {
            out.seg[0] = .{ .lo = -INF, .hi = tr };
        } else {
            out.seg[0] = .{ .lo = tr, .hi = INF };
        }
        return out;
    }
    if (!has_roots) {
        if (A < 0.0) {
            out.n = 1;
            out.seg[0] = .{ .lo = -INF, .hi = INF };
        }
        return out;
    }
    if (A > 0.0) {
        out.n = 1;
        out.seg[0] = .{ .lo = r0, .hi = r1 };
    } else {
        out.n = 2;
        out.seg[0] = .{ .lo = -INF, .hi = r0 };
        out.seg[1] = .{ .lo = r1, .hi = INF };
    }
    return out;
}

inline fn solidPick(quad: QuadIv, slab: Slab) ?Trace {
    var i: u2 = 0;
    while (i < quad.n) : (i += 1) {
        const qs = quad.seg[i];
        const lo = @max(qs.lo, slab.lo);
        const hi = @min(qs.hi, slab.hi);
        if (lo > hi) continue;
        if (hi <= MOSAIC_S_NEAR) continue;
        if (lo > MOSAIC_S_NEAR) {
            if (lo > MOSAIC_S_FAR) return null;
            const det = if (slab.lo > qs.lo) slab.dlo else .quadric;
            return .{ .t = lo, .detail = det };
        }
        if (hi > MOSAIC_S_FAR) return null;
        const det = if (slab.hi < qs.hi) slab.dhi else .quadric;
        return .{ .t = hi, .detail = det };
    }
    return null;
}

"#;

fn zig_trace_prim(sphere: bool, glow: bool, capsule: bool, boxk: bool) -> String {
    // the SOLID arms — the generic tracePrim's math VERBATIM per declared
    // kind (the manifest's classes; a foreign resident kind cannot exist).
    // Wave 2: the capsule's CONVEX-UNION LAW and the box's 3-slab are the
    // generic arms transcribed verbatim — the cold path's strongest proof.
    let mut arms = String::new();
    if sphere {
        arms.push_str(r#".ellipsoid => {
            // the SPHERE archetype (the manifest's a == b == c contract).
            // S1 (L1): k = k0 = k1 = k2 (identical bits, enforced at pack) —
            // one load feeds the verbatim generic tree. The tree itself is
            // untouched: same association, same ops, same bits.
            const k = cl.k0;
            var r: [2]f32 = undefined;
            const has = solveQuad(
                k * dx * dx + k * dy * dy + k * dz * dz,
                k * lx * dx + k * ly * dy + k * lz * dz,
                k * lx * lx + k * ly * ly + k * lz * lz - 1.0,
                &r,
            );
            const A = k * dx * dx + k * dy * dy + k * dz * dz;
            const h = k * lx * dx + k * ly * dy + k * lz * dz;
            const C = k * lx * lx + k * ly * ly + k * lz * lz - 1.0;
            // self-bounded: the slab is everything (a sphere's A >= 0; the
            // generic quadInside's A < 0 branches are unreachable dead code
            // but kept VERBATIM here — this is the cold path, and verbatim
            // is the strongest proof)
            const slab = Slab{ .lo = -INF, .hi = INF, .dlo = .slab_z0, .dhi = .slab_z1 };
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), slab);
        },
"#);
    }
    if boxk {
        arms.push_str(r#"        .box => {
            // unit-cube trick: scale local coords by the reciprocal half
            // extents, then 3 slabs to +-1. NaN-free: axis-parallel rays
            // (d'_i == 0) are an explicit inside/outside branch.
            const ox = lx * cl.k0;
            const oy = ly * cl.k1;
            const oz = lz * cl.k2;
            const ddx = dx * cl.k0;
            const ddy = dy * cl.k1;
            const ddz = dz * cl.k2;
            var lo = -std.math.inf(f32);
            var hi = std.math.inf(f32);
            var dlo: Detail = .quadric;
            var dhi: Detail = .quadric;
            // x slab
            if (ddx == 0.0) {
                if (ox < -1.0 or ox > 1.0) return null;
            } else {
                const rcp = 1.0 / ddx;
                const ta = (-1.0 - ox) * rcp;
                const tb = (1.0 - ox) * rcp;
                const ta2 = @min(ta, tb);
                const tb2 = @max(ta, tb);
                if (ta2 > lo) {
                    lo = ta2;
                    dlo = if (ta <= tb) .box_neg_x else .box_pos_x;
                }
                if (tb2 < hi) {
                    hi = tb2;
                    dhi = if (ta <= tb) .box_pos_x else .box_neg_x;
                }
            }
            // y slab
            if (ddy == 0.0) {
                if (oy < -1.0 or oy > 1.0) return null;
            } else {
                const rcp = 1.0 / ddy;
                const ta = (-1.0 - oy) * rcp;
                const tb = (1.0 - oy) * rcp;
                const ta2 = @min(ta, tb);
                const tb2 = @max(ta, tb);
                if (ta2 > lo) {
                    lo = ta2;
                    dlo = if (ta <= tb) .box_neg_y else .box_pos_y;
                }
                if (tb2 < hi) {
                    hi = tb2;
                    dhi = if (ta <= tb) .box_pos_y else .box_neg_y;
                }
            }
            // z slab
            if (ddz == 0.0) {
                if (oz < -1.0 or oz > 1.0) return null;
            } else {
                const rcp = 1.0 / ddz;
                const ta = (-1.0 - oz) * rcp;
                const tb = (1.0 - oz) * rcp;
                const ta2 = @min(ta, tb);
                const tb2 = @max(ta, tb);
                if (ta2 > lo) {
                    lo = ta2;
                    dlo = if (ta <= tb) .box_neg_z else .box_pos_z;
                }
                if (tb2 < hi) {
                    hi = tb2;
                    dhi = if (ta <= tb) .box_pos_z else .box_neg_z;
                }
            }
            if (lo > hi) return null;
            if (lo > MOSAIC_S_NEAR) {
                if (lo > MOSAIC_S_FAR) return null;
                return .{ .t = lo, .detail = dlo };
            }
            if (hi <= MOSAIC_S_NEAR or hi > MOSAIC_S_FAR) return null;
            return .{ .t = hi, .detail = dhi };
        },
"#);
    }
    if capsule {
        arms.push_str(r#"        .capsule => {
            // v72: the CONVEX-UNION LAW. The capsule = cylinder(z-slab) ∪
            // sphere@(0,0,z0,a) ∪ sphere@(0,0,z1,a) — a convex body, so
            // the ray's inside-set is ONE interval:
            //   T_in  = min over pieces of the piece's interval entry
            //   T_out = max over pieces of the piece's interval exit
            // (pointwise-OR membership: the union of the pieces' intervals
            // is one interval because the body is convex; its ends are the
            // min entry / max exit.) Then the usual near/far pick. The
            // slab-bound entry can never win against the cap sphere's in
            // exact math (a point crossing the cap plane inside the radius
            // is strictly inside that sphere) — in float it can win by an
            // ulp on seam-razor rays; the detail then names the flat cap
            // normal at a point that is visually the seam (both normals
            // agree there in exact math — the seam is continuous).
            const k0 = cl.k0; // 1/a^2
            var t_in: f32 = INF;
            var t_out: f32 = -INF;
            var det_in: Detail = .quadric;
            var det_out: Detail = .quadric;
            // --- the cylinder piece (A >= 0: dx^2+dy^2 >= 0) ---
            if (zSlab(lz, dz, cl.z0, cl.z1)) |s| {
                var rc: [2]f32 = undefined;
                const A = k0 * (dx * dx + dy * dy);
                const h = k0 * (lx * dx + ly * dy);
                const C = k0 * (lx * lx + ly * ly) - 1.0;
                const has = solveQuad(A, h, C, &rc);
                const qiv = quadInside(A, h, C, has, rc[0], rc[1]);
                var bi: u2 = 0;
                while (bi < qiv.n) : (bi += 1) {
                    const lo = @max(qiv.seg[bi].lo, s.lo);
                    const hi = @min(qiv.seg[bi].hi, s.hi);
                    if (lo > hi) continue;
                    if (lo < t_in) {
                        t_in = lo;
                        det_in = if (s.lo > qiv.seg[bi].lo) s.dlo else .quadric;
                    }
                    if (hi > t_out) {
                        t_out = hi;
                        det_out = if (s.hi < qiv.seg[bi].hi) s.dhi else .quadric;
                    }
                }
            }
            // --- the two cap spheres ---
            inline for (.{ .{ cl.z0, Detail.cap_z0 }, .{ cl.z1, Detail.cap_z1 } }) |cap| {
                const oz = lz - cap[0];
                var rs: [2]f32 = undefined;
                const As = k0 * (dx * dx + dy * dy + dz * dz);
                const hs = k0 * (lx * dx + ly * dy + oz * dz);
                const Cs = k0 * (lx * lx + ly * ly + oz * oz) - 1.0;
                if (solveQuad(As, hs, Cs, &rs)) {
                    if (rs[0] < t_in) {
                        t_in = rs[0];
                        det_in = cap[1];
                    }
                    if (rs[1] > t_out) {
                        t_out = rs[1];
                        det_out = cap[1];
                    }
                }
            }
            if (t_in > t_out) return null; // the empty union
            // the solidPick near/far rule over the ONE interval
            if (t_out <= MOSAIC_S_NEAR) return null;
            if (t_in > MOSAIC_S_NEAR) {
                if (t_in > MOSAIC_S_FAR) return null;
                return .{ .t = t_in, .detail = det_in };
            }
            if (t_out > MOSAIC_S_FAR) return null;
            return .{ .t = t_out, .detail = det_out };
        },
"#);
    }
    if glow {
        arms.push_str("        .glow => unreachable, // handled on the world-frame path (the bridge answers ERR_GLOW)\n");
    }
    arms.push_str("        else => unreachable, // a kind byte outside this manifest's classes cannot be resident");
    if sphere {
        return format!(
r#"// ---------------- per-kind trace (the ONE code path) ----------------

fn tracePrim(
    cl: *const ColdRow,
    lx: f32,
    ly: f32,
    lz: f32,
    dx: f32,
    dy: f32,
    dz: f32,
) ?Trace {{
    @setFloatMode(.strict);
    switch (cl.kind) {{
{arms}
    }}
}}

"#,
            arms = arms,
        );
    }
    // glow-only: every resident row is an emission field; the bridge answers
    // ERR_GLOW before any call can arrive here
    return r#"// ---------------- per-kind trace (the ONE code path) ----------------

fn tracePrim(
    cl: *const ColdRow,
    lx: f32,
    ly: f32,
    lz: f32,
    dx: f32,
    dy: f32,
    dz: f32,
) ?Trace {
    @setFloatMode(.strict);
    _ = cl;
    _ = lx;
    _ = ly;
    _ = lz;
    _ = dx;
    _ = dy;
    _ = dz;
    // no solid classes in this manifest — unreachable by contract
    return null;
}

"#
        .to_string();
}

/// traceWorld / normalWorld — VERBATIM (the exact gameplay probes; the prep
/// rows they read are identity for sphere rows, so the rotation math is an
/// exact identity there — kept verbatim for NaN-input parity with generic).
const ZIG_PROBES: &str = r#"// ---------------- public world-frame single-ray probes ----------------

/// Visible-surface t of prim `id` along the world ray (dx, dy, dz)|1,
/// camera at the prep's cam_pos. null = miss.
pub fn traceWorld(
    tab: *const PrimTable,
    prep: []const Prep,
    id: u32,
    dx: f32,
    dy: f32,
    dz: f32,
) ?Trace {
    @setFloatMode(.strict);
    const p = &prep[id];
    const ldx = p.r0x * dx + p.r0y * dy + p.r0z * dz;
    const ldy = p.r1x * dx + p.r1y * dy + p.r1z * dz;
    const ldz = p.r2x * dx + p.r2y * dy + p.r2z * dz;
    return tracePrim(&tab.cold[id], p.lx, p.ly, p.lz, ldx, ldy, ldz);
}

/// World normal of that hit (outward convention) — same recompute-then-
/// gradient contract as the pixel loop's winner shading.
pub fn normalWorld(
    tab: *const PrimTable,
    prep: []const Prep,
    id: u32,
    dx: f32,
    dy: f32,
    dz: f32,
    tr: Trace,
) [3]f32 {
    return shadeNormal(&tab.cold[id], &prep[id], dx, dy, dz, tr);
}

"#;

fn zig_shade_normal(sphere: bool, glow: bool, capsule: bool, boxk: bool) -> String {
    if !sphere && !capsule && !boxk {
        // glow-only: no surface class exists; the bridge answers ERR_GLOW
        // before any call can arrive here (the manifest declares no solid)
        return r#"// ---------------- shading (the winner's normal) ----------------

fn shadeNormal(
    cl: *const ColdRow,
    p: *const Prep,
    dx: f32,
    dy: f32,
    dz: f32,
    tr: Trace,
) [3]f32 {
    _ = cl;
    _ = p;
    _ = dx;
    _ = dy;
    _ = dz;
    _ = tr;
    // no solid classes in this manifest — unreachable by contract
    return .{ 0, 0, 0 };
}

"#
        .to_string();
    }
    let mut arms = String::new();
    if sphere {
        arms.push_str(r#".ellipsoid => {
            // S1 (L1): one k load, the generic tree verbatim
            const k = cl.k0;
            nx = k * hx;
            ny = k * hy;
            nz = k * hz;
        },
"#);
    }
    if boxk {
        arms.push_str(r#"        .box, .disc => {
            // flat faces: the detail IS the normal (disc: the plane's,
            // facing the ray origin side)
            switch (tr.detail) {
                .box_neg_x => nx = -1.0,
                .box_pos_x => nx = 1.0,
                .box_neg_y => ny = -1.0,
                .box_pos_y => ny = 1.0,
                .box_neg_z => nz = -1.0,
                .box_pos_z => nz = 1.0,
                .quadric => nz = if (ldz > 0.0) -1.0 else 1.0, // disc plane
                else => {},
            }
        },
"#);
    }
    if capsule {
        arms.push_str(r#"        .capsule => {
            // v72: side = the cylinder's radial gradient (hx, hy, 0); cap =
            // the sphere's (hit - cap_center). At the seam circle the two
            // agree (the sphere gradient there is radial with z-component
            // 0) — normal-continuous by construction, no crease to shade.
            if (tr.detail == .cap_z0 or tr.detail == .cap_z1) {
                const zc = if (tr.detail == .cap_z0) cl.z0 else cl.z1;
                nx = hx;
                ny = hy;
                nz = hz - zc;
            } else {
                nx = hx;
                ny = hy;
            }
        },
"#);
    }
    if glow {
        arms.push_str("        .glow => {},\n");
    }
    arms.push_str("        else => unreachable, // a kind byte outside this manifest's classes cannot be resident");
    let direct_fn = if sphere {
        r#"
/// The store step's direct normal — shadeNormal's sphere tree verbatim,
/// with t supplied by the caller (the vec solve's bt; G7-pinned equal to
/// the scalar tree's t). No detail code: a sphere's gradient is k*(l+t*d).
pub fn shadeNormalSphereFromT(
    cl: *const ColdRow,
    p: *const Prep,
    dx: f32,
    dy: f32,
    dz: f32,
    t: f32,
) [3]f32 {
    @setFloatMode(.strict);
    // local ray (shadeNormal's expressions verbatim)
    const ldx = p.r0x * dx + p.r0y * dy + p.r0z * dz;
    const ldy = p.r1x * dx + p.r1y * dy + p.r1z * dz;
    const ldz = p.r2x * dx + p.r2y * dy + p.r2z * dz;
    // local hit point + the gradient (S1: one k load, the generic tree)
    const k = cl.k0;
    const hx = p.lx + t * ldx;
    const hy = p.ly + t * ldy;
    const hz = p.lz + t * ldz;
    const nx = k * hx;
    const ny = k * hy;
    const nz = k * hz;
    // to world (shadeNormal's tail verbatim)
    var wx = p.r0x * nx + p.r1x * ny + p.r2x * nz;
    var wy = p.r0y * nx + p.r1y * ny + p.r2y * nz;
    var wz = p.r0z * nx + p.r1z * ny + p.r2z * nz;
    const len = @sqrt(wx * wx + wy * wy + wz * wz);
    if (len > 0.0) {
        wx /= len;
        wy /= len;
        wz /= len;
    }
    return .{ wx, wy, wz };
}
"#
    } else {
        ""
    };
    return format!(
r#"// ---------------- shading (the winner's normal) ----------------

fn shadeNormal(
    cl: *const ColdRow,
    p: *const Prep,
    dx: f32,
    dy: f32,
    dz: f32, // WORLD ray dir
    tr: Trace,
) [3]f32 {{
    @setFloatMode(.strict);
    // local ray
    const ldx = p.r0x * dx + p.r0y * dy + p.r0z * dz;
    const ldy = p.r1x * dx + p.r1y * dy + p.r1z * dz;
    const ldz = p.r2x * dx + p.r2y * dy + p.r2z * dz;
    // local hit point
    const hx = p.lx + tr.t * ldx;
    const hy = p.ly + tr.t * ldy;
    const hz = p.lz + tr.t * ldz;
    var nx: f32 = 0;
    var ny: f32 = 0;
    var nz: f32 = 0;
    switch (cl.kind) {{
{arms}
    }}
    // to world (R rows are R^-1's rows; R * n uses them column-wise)
    var wx = p.r0x * nx + p.r1x * ny + p.r2x * nz;
    var wy = p.r0y * nx + p.r1y * ny + p.r2y * nz;
    var wz = p.r0z * nx + p.r1z * ny + p.r2z * nz;
    const len = @sqrt(wx * wx + wy * wy + wz * wz);
    if (len > 0.0) {{
        wx /= len;
        wy /= len;
        wz /= len;
    }}
    return .{{ wx, wy, wz }};
}}
{direct_fn}
"#,
        arms = arms,
        direct_fn = direct_fn,
    );
}

const ZIG_HIT: &str = r#"// ---------------- the pixel / tile renderer ----------------

pub const NO_HIT: u32 = 0xFFFFFFFF;

/// One output pixel: the solid winner (min entry t) + the additive glow
/// accumulation (unoccluded, sort-free, id order). gr..ga semantics per the
/// manifest: the legacy glow accumulation (no style — bit-identical, RG4) or
/// the FUSED final color (style(winner) + additive glow — the style plane,
/// RG3). 40 B, ABI-pinned.
pub const Hit = extern struct {
    t: f32 = -1.0, // solid hit t; < 0 = no solid (glow may still be > 0)
    id: u32 = NO_HIT,
    zq: u32 = 0, // floor(t / 0.25mm), the deterministic surface
    nx: f32 = 0,
    ny: f32 = 0,
    nz: f32 = 0,
    gr: f32 = 0,
    gg: f32 = 0,
    gb: f32 = 0,
    ga: f32 = 0,
};

comptime {
    if (@sizeOf(Hit) != 40) @compileError("Hit must be 40 bytes (ABI-stable: lila.h promises LILA_MOSAIC_HIT_STRIDE=40)");
}

/// v74: extern — crosses the ABI as the oracle render's opt-in counters
/// (48 B: six u64 lanes; lila.h pins the layout).
pub const Stats = extern struct {
    visited: u64 = 0,
    rejected: u64 = 0,
    skipped: u64 = 0,
    glow_adds: u64 = 0,
    solid_traces: u64 = 0,
    solid_hits: u64 = 0,
};

comptime {
    if (@sizeOf(Stats) != 48) @compileError("Stats must be 48 bytes (ABI-stable: lila.h promises LILA_MOSAIC_STATS_STRIDE=48)");
}

"#;

/// TileRange + slopeBoxToTiles — VERBATIM (the binning exemption's shared
/// tail: the slope box -> tile box conversion, integer-deterministic).
const ZIG_BINS_COMMON: &str = r#"// ---------------- pass 0: binning (per-kind conservative bounds) ----------------

pub const TileRange = struct {
    tx0: u32,
    ty0: u32,
    tx1: u32, // inclusive
    ty1: u32,
};

/// A (u, v) slope box -> the tile box, shared by every bound. Unbounded
/// sides arrive as the +-1e30 sentinels and are clamped in FLOAT space
/// before the int conversion.
fn slopeBoxToTiles(
    u_lo: f32,
    u_hi: f32,
    v_lo: f32,
    v_hi: f32,
    cam: *const Camera,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const inv_du = 1.0 / du;
    const inv_dv = 1.0 / dv;
    const tl = @as(f32, @floatFromInt(MOSAIC_TILE));
    const x_lo_f = @max(@min(((u_lo + cam.ut) * inv_du - 0.5) / tl, 1e8), -1e8);
    const x_hi_f = @max(@min(((u_hi + cam.ut) * inv_du - 0.5) / tl, 1e8), -1e8);
    const y_lo_f = @max(@min(((cam.vt - v_hi) * inv_dv - 0.5) / tl, 1e8), -1e8);
    const y_hi_f = @max(@min(((cam.vt - v_lo) * inv_dv - 0.5) / tl, 1e8), -1e8);
    var tx0: i32 = @intFromFloat(@floor(x_lo_f));
    var tx1: i32 = @intFromFloat(@floor(x_hi_f));
    var ty0: i32 = @intFromFloat(@floor(y_lo_f));
    var ty1: i32 = @intFromFloat(@floor(y_hi_f));
    if (tx0 < 0) tx0 = 0;
    if (ty0 < 0) ty0 = 0;
    const txm: i32 = @intCast(ntx - 1);
    const tym: i32 = @intCast(nty - 1);
    if (tx1 > txm) tx1 = txm;
    if (ty1 > tym) ty1 = tym;
    if (tx1 < tx0 or ty1 < ty0) return null;
    return .{
        .tx0 = @intCast(tx0),
        .ty0 = @intCast(ty0),
        .tx1 = @intCast(tx1),
        .ty1 = @intCast(ty1),
    };
}

"#;

fn zig_bin_prim(capsule: bool, boxk: bool) -> String {
    let mut extra = String::new();
    if boxk {
        extra.push_str(r#"/// v72: the BOX's exact projected-corner hull. The perspective image of a
/// convex polytope whose vertices are all in front of the camera IS the
/// convex hull of the projected vertices. Proof: the gnomonic map takes
/// q = sum(l_i v_i) (a convex combination) to sum(mu_i pi(v_i)) with
/// mu_i = l_i z_i / sum(l_j z_j) >= 0, sum(mu_i) = 1 — still a convex
/// combination, just renormalized by depth. So pi(body) =
/// hull(pi(vertices)) EXACTLY, and the AABB of the 8 projected corners
/// bounds the image on both axes. ZERO transcendentals: the whole path
/// is +,-,*,/ (correctly rounded -> bit-identical on every platform);
/// the 0.1% slack only has to cover the ~1/2-ulp rounding of the 8
/// divisions (it covers asin/atan2/tan noise on the sphere path — the
/// same constant, one slack policy). An oblong corridor box's bounding
/// sphere is up to ~1.73x too fat in ANGLE on every axis (rb =
/// sqrt(a^2+b^2+c^2) vs the actual sliver) — the hull hugs the real
/// footprint. (The half extents are recovered as 1/k — within 1 ulp of
/// the packed values, ~7000x inside the slack.)
fn binBoxHull(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const h = &tab.hot[i];
    const cl = &tab.cold[i];
    // R's columns (local->world), the prepFrame expressions verbatim:
    // m0/m1/m2 are the images of the local x/y/z axes. R*(sx,sy,sz) =
    // sx*m0 + sy*m1 + sz*m2 (column form).
    const xx = cl.qx * cl.qx;
    const yy = cl.qy * cl.qy;
    const zz = cl.qz * cl.qz;
    const xy = cl.qx * cl.qy;
    const xz = cl.qx * cl.qz;
    const yz = cl.qy * cl.qz;
    const wx = cl.qw * cl.qx;
    const wy = cl.qw * cl.qy;
    const wz = cl.qw * cl.qz;
    const m0x = 1.0 - 2.0 * (yy + zz);
    const m0y = 2.0 * (xy + wz);
    const m0z = 2.0 * (xz - wy);
    const m1x = 2.0 * (xy - wz);
    const m1y = 1.0 - 2.0 * (xx + zz);
    const m1z = 2.0 * (yz + wx);
    const m2x = 2.0 * (xz + wy);
    const m2y = 2.0 * (yz - wx);
    const m2z = 1.0 - 2.0 * (xx + yy);
    // the half extents ride the reciprocal k rows (1/k0 = hx, +-1 ulp —
    // ~7000x inside the 0.1% slack below)
    const hx = 1.0 / cl.k0;
    const hy = 1.0 / cl.k1;
    const hz = 1.0 / cl.k2;
    var u_lo: f32 = 1e30;
    var u_hi: f32 = -1e30;
    var v_lo: f32 = 1e30;
    var v_hi: f32 = -1e30;
    var zmax: f32 = -1e30;
    var behind = false;
    var cb: u8 = 0;
    while (cb < 8) : (cb += 1) {
        const sx: f32 = if (cb & 1 != 0) hx else -hx;
        const sy: f32 = if (cb & 2 != 0) hy else -hy;
        const sz: f32 = if (cb & 4 != 0) hz else -hz;
        // v78: the camera frame (prepFrame's oc) — project the corner
        // RELATIVE to the pinhole, not to the world origin
        const px = h.cx + sx * m0x + sy * m1x + sz * m2x - cam_pos[0];
        const py = h.cy + sx * m0y + sy * m1y + sz * m2y - cam_pos[1];
        const pz = h.cz + sx * m0z + sy * m1z + sz * m2z - cam_pos[2];
        if (pz <= 0.0) {
            behind = true; // the hull argument needs every vertex in front
            break;
        }
        if (pz > zmax) zmax = pz;
        const inv_z = 1.0 / pz;
        const u = px * inv_z;
        const v = py * inv_z;
        if (u < u_lo) u_lo = u;
        if (u > u_hi) u_hi = u;
        if (v < v_lo) v_lo = v;
        if (v > v_hi) v_hi = v;
    }
    if (behind) {
        // the box straddles the camera plane: its image wraps the horizon
        // — the conservative sphere bound takes over
        return binPrimSphereExact(tab, i, cam, cam_pos, ntx, nty);
    }
    if (zmax < MOSAIC_S_NEAR) return null; // entirely behind the near plane
    // the sign-independent slack (the module's one policy)
    u_lo -= @abs(u_lo) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    u_hi += @abs(u_hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    v_lo -= @abs(v_lo) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    v_hi += @abs(v_hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

"#);
    }
    if capsule {
        extra.push_str(r#"/// v72/v78.2: the CAPSULE's bound — the per-axis UNION of its two end
/// spheres' EXACT CONIC intervals (axisConicRange — the quadratic-root
/// closed form, ZERO transcendentals). Sound because the capsule IS the
/// convex hull of its two cap balls: image(capsule) =
/// hull(image(ball0) ∪ image(ball1)) ⊆ AABB(image(ball0) ∪ image(ball1))
/// ⊆ the per-axis union of the two balls' exact tangent-slope intervals
/// (each ball's per-axis image extremes ARE its tangent slopes — the
/// exact bound, twice, both in closed form). The straddle guard above
/// guarantees both end balls are fully forward when we get here (their
/// shared z-min tops r), so every call takes the quadratic branch;
/// null (a wrapped axis disk) still conservatively unbounds the axis —
/// the image really does wrap the horizon there. Whole-screen if the
/// camera is inside either end ball (checked above — then it is inside
/// the capsule).
fn binCapsule(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const h = &tab.hot[i];
    const cl = &tab.cold[i];
    const r = 1.0 / @sqrt(cl.k0); // the radius (k0 = 1/a^2; +-1 ulp, slack eats it)
    // R's column 2 (the local z axis, in world) — the segment direction
    const xx = cl.qx * cl.qx;
    const yy = cl.qy * cl.qy;
    const xz = cl.qx * cl.qz;
    const yz = cl.qy * cl.qz;
    const wx = cl.qw * cl.qx;
    const wy = cl.qw * cl.qy;
    const ax = 2.0 * (xz + wy);
    const ay = 2.0 * (yz - wx);
    const az = 1.0 - 2.0 * (xx + yy);
    // v78: end spheres in the CAMERA frame (prepFrame's oc)
    const e0x = h.cx + cl.z0 * ax - cam_pos[0];
    const e0y = h.cy + cl.z0 * ay - cam_pos[1];
    const e0z = h.cz + cl.z0 * az - cam_pos[2];
    const e1x = h.cx + cl.z1 * ax - cam_pos[0];
    const e1y = h.cy + cl.z1 * ay - cam_pos[1];
    const e1z = h.cz + cl.z1 * az - cam_pos[2];
    // behind-cull: the capsule's z-extent tops out at max(end z) + r
    if (@max(e0z, e1z) + r < MOSAIC_S_NEAR) return null;
    // camera inside either end ball -> inside the capsule -> whole screen
    const in0 = e0x * e0x + e0y * e0y + e0z * e0z <= r * r;
    const in1 = e1x * e1x + e1y * e1y + e1z * e1z <= r * r;
    if (in0 or in1) return .{ .tx0 = 0, .ty0 = 0, .tx1 = ntx - 1, .ty1 = nty - 1 };
    // v78.1 STRADDLE GUARD (the wave-2 gate's finding): the union-of-
    // tangent-ranges argument needs every piece IN FRONT — a convex
    // combination of a forward and a behind point maps projectively with
    // a NEGATIVE weight (extrapolation, not interpolation), so the hull's
    // forward image can exceed BOTH end balls' ranges (binBoxHull's
    // `behind` law). A capsule whose z-extent contains 0 crosses the
    // camera plane: the conservative bounding-sphere cone takes over
    // (it also answers the middle-cylinder camera-inside case).
    if (@min(e0z, e1z) - r <= 0.0 and @max(e0z, e1z) + r >= 0.0) {
        return binPrimSphereExact(tab, i, cam, cam_pos, ntx, nty);
    }
    var u_lo: f32 = -1e30;
    var u_hi: f32 = 1e30;
    var v_lo: f32 = -1e30;
    var v_hi: f32 = 1e30;
    if (axisConicRange(e0x, e0z, r)) |a| {
        if (axisConicRange(e1x, e1z, r)) |b| {
            u_lo = @min(a[0], b[0]);
            u_hi = @max(a[1], b[1]);
        }
    }
    if (axisConicRange(e0y, e0z, r)) |a| {
        if (axisConicRange(e1y, e1z, r)) |b| {
            v_lo = @min(a[0], b[0]);
            v_hi = @max(a[1], b[1]);
        }
    }
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

"#);
    }
    // the dispatch: only the DECLARED kinds' bounds exist (S5). The
    // capsule's per-axis conic union and the box's projected-corner hull
    // run camera-relative like the exact conic (the §11 finding #2 fix).
    let dispatch_body = if capsule || boxk {
        let mut d = String::from("    switch (tab.cold[i].kind) {\n");
        if boxk { d.push_str("        .box => return binBoxHull(tab, i, cam, cam_pos, ntx, nty),\n"); }
        if capsule { d.push_str("        .capsule => return binCapsule(tab, i, cam, cam_pos, ntx, nty),\n"); }
        d.push_str("        else => return binPrimSphereExact(tab, i, cam, cam_pos, ntx, nty),\n");
        d.push_str("    }");
        d
    } else {
        "    return binPrimSphereExact(tab, i, cam, cam_pos, ntx, nty);".to_string()
    };
    return format!(
r#"/// v72/v78: the SPHERE/GLOW arm — the EXACT projected-conic bound in
/// the CAMERA frame (prepFrame's oc = c − cam_pos; the §11 finding #2
/// fix). Per axis, the image's slope extremes are the two tangent lines
/// from the origin to the circle (c_axis, cz, r) — the x-z cross-section
/// argument: the tangent PLANE through the origin containing the y-axis
/// is tangent to the sphere <=> the LINE nx*x + nz*z = 0 is tangent to
/// the cross-section circle (the same distance equation), so the u-range
/// of the image is EXACTLY the u-range of the 2D tangent pair, which
/// axisConicRange solves in closed form (the quadratic's roots — one
/// sqrt + one division, zero asin/atan2/tan). null = that axis's shadow
/// wraps (the origin inside the axis disk) — unbounded, e.g. a sphere
/// above the camera genuinely spans the horizon. The finite sides carry
/// the sign-independent 0.1% outward slack (lo − |lo|*eps − abs,
/// hi + |hi|*eps + abs — v71.1: the slack must point OUTWARD regardless
/// of each bound's SIGN; v70 multiplied, which shrank positive
/// intervals, and the first repair divided, which shrank negative ones —
/// two razors, one per sign, both found by the vs-bench's splat arm as
/// single lost glow terms in 230k/2M pixels) so the ~1-2 ulp drift
/// between the closed-form roots and the oracle's atan2/asin/tan values
/// can never flip a tile index (RG2's ray-truth battery pins coverage;
/// +,-,*,/,sqrt are correctly rounded — the bound is platform-bit-stable
/// where the transcendentals were not).
fn binPrimSphereExact(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {{
    const h = &tab.hot[i];
    // the prep frame (prepFrame's oc expressions verbatim)
    const ox = h.cx - cam_pos[0];
    const oy = h.cy - cam_pos[1];
    const oz = h.cz - cam_pos[2];
    const rb = h.rb;
    // behind-cull (the generic law, camera-relative): the whole body at
    // z < S_NEAR is unreachable by the pinhole rays (their t IS their z)
    if (oz + rb < MOSAIC_S_NEAR) return null;
    // camera inside the support ball: the image really wraps the horizon
    const oc2 = ox * ox + oy * oy + oz * oz;
    if (oc2 <= rb * rb) return .{{ .tx0 = 0, .ty0 = 0, .tx1 = ntx - 1, .ty1 = nty - 1 }};
    var u_lo: f32 = -1e30;
    var u_hi: f32 = 1e30;
    var v_lo: f32 = -1e30;
    var v_hi: f32 = 1e30;
    if (axisConicRange(ox, oz, rb)) |r| {{
        u_lo = r[0];
        u_hi = r[1];
    }}
    if (axisConicRange(oy, oz, rb)) |r| {{
        v_lo = r[0];
        v_hi = r[1];
    }}
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}}

/// One axis's EXACT hit-slope interval of the support ball, closed form
/// (null = unbounded/wrapped — the ±1e30 sentinels stay). TWO regimes,
/// separated exactly by |z| vs r: fully forward = the finite tangent-slope
/// interval (the quadratic's two roots); camera-plane straddler = the
/// ONE-SIDED forward arc. NaN inputs fall into the sentinel arms.
inline fn axisConicRange(c_ax: f32, z: f32, r: f32) ?[2]f32 {{
    const sx = c_ax * c_ax + z * z - r * r;
    if (!(sx > 0.0)) return null; // the axis disk contains the origin: wrapped
    const q = @sqrt(sx);
    const denom = z * z - r * r;
    if (denom > 0.0) {{
        // fully forward: the exact finite tangent-slope interval
        const inv = 1.0 / denom;
        const lo = (c_ax * z - r * q) * inv;
        const hi = (c_ax * z + r * q) * inv;
        return .{{
            lo - @abs(lo) * (MOSAIC_BIN_SLACK - 1.0) - 1e-6,
            hi + @abs(hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6,
        }};
    }}
    // camera-plane straddler: the one-sided forward arc
    const zq = z * q;
    const cr = c_ax * r;
    if (c_ax > 0.0) {{
        const lo = (c_ax * q - z * r) / (zq + cr);
        return .{{ lo - @abs(lo) * (MOSAIC_BIN_SLACK - 1.0) - 1e-6, 1e30 }};
    }}
    const hi = (c_ax * q + z * r) / (zq - cr);
    return .{{ -1e30, hi + @abs(hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6 }};
}}

{extra}
/// The shipped bound for THIS manifest, per declared kind: sphere/glow ->
/// the exact conic (S4 — the quadratic-root closed form), capsule -> the
/// per-axis union of the two end balls' exact conic intervals (closed
/// form, camera-relative), box -> the projected-corner hull. ZERO
/// transcendentals anywhere in the module's binning. The visit ORDER is
/// untouched — binning is the exemption's domain, pinned conservative by
/// RG2's ray-truth battery.
pub fn binPrim(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {{{{
{dispatch_body}
}}}}

"#,
        extra = extra,
        dispatch_body = dispatch_body,
    );
}

/// tBucket + DrawPlan + planFrameInto + Bins + buildBinsPlanned — VERBATIM
/// (the counting sort + CSR machinery: the (bucket, id) plan order IS the
/// tie law, never reordered by synthesis).
const ZIG_PLAN: &str = r#"/// v72: the front-to-back draw-order bucket (0.25 m buckets over
/// [-8 m, +56 m)). floor() of a strict-float value is bit-identical on
/// every platform, and the sort itself is integer — the draw order is
/// deterministic by construction.
pub fn tBucket(t: f32) u8 {
    const b = @floor((t + 8.0) * 4.0);
    if (b <= 0.0) return 0;
    if (b >= 255.0) return 255;
    return @intFromFloat(b);
}

pub const DrawPlan = struct {
    order: []u16,
    ranges: []?TileRange,
};

/// Sort the frame near-first + bound every prim once (into CALLER-OWNED
/// slices; the bridge passes its statics). v78: cam_pos feeds the bounds —
/// the binning runs in the PREP frame (the camera-relative oc), exactly
/// like the oracle's (the §11 finding #2 fix, both modules).
pub fn planFrameInto(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    cam_pos: [3]f32,
    order: []u16,
    ranges: []?TileRange,
) void {
    const n: usize = tab.count();
    const ntx = tilesX(cam.w);
    const nty = tilesY(cam.h);
    var bcnt = std.mem.zeroes([256]u16);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        ranges[i] = binPrim(tab, i, cam, cam_pos, ntx, nty);
        bcnt[tBucket(prep[i].t_base)] += 1;
    }
    var bstart = std.mem.zeroes([257]u16);
    var acc: u16 = 0;
    var b: u32 = 0;
    while (b < 256) : (b += 1) {
        bstart[b] = acc;
        acc += bcnt[b];
    }
    bstart[256] = acc;
    i = 0;
    while (i < n) : (i += 1) {
        const bk = tBucket(prep[i].t_base);
        order[bstart[bk]] = @intCast(i);
        bstart[bk] += 1;
    }
}

pub const Bins = struct {
    counts: []u16, // ntx*nty; doubles as the fill cursor
    offsets: []u32, // ntx*nty + 1
    flat: []u16,

    pub const OutOfMarks = error{OutOfMarks};

    pub fn beginFrame(self: *Bins) void {
        @memset(self.counts, 0);
    }

    pub fn countMark(self: *Bins, r: *const TileRange, ntx: u32) void {
        var ty = r.ty0;
        while (ty <= r.ty1) : (ty += 1) {
            var tx = r.tx0;
            while (tx <= r.tx1) : (tx += 1) {
                const t = ty * ntx + tx;
                if (self.counts[t] < MOSAIC_MAX_LIST) self.counts[t] += 1;
            }
        }
    }

    pub fn build(self: *Bins) OutOfMarks!void {
        self.offsets[0] = 0;
        for (self.counts, 0..) |cnt, t| self.offsets[t + 1] = self.offsets[t] + cnt;
        if (self.offsets[self.counts.len] > self.flat.len) return error.OutOfMarks;
        @memset(self.counts, 0);
    }

    pub fn fillMark(self: *Bins, id: u16, r: *const TileRange, ntx: u32) void {
        var ty = r.ty0;
        while (ty <= r.ty1) : (ty += 1) {
            var tx = r.tx0;
            while (tx <= r.tx1) : (tx += 1) {
                const t = ty * ntx + tx;
                if (self.counts[t] < MOSAIC_MAX_LIST) {
                    self.flat[self.offsets[t] + self.counts[t]] = id;
                    self.counts[t] += 1;
                }
            }
        }
    }

    pub fn list(self: *const Bins, t: u32) []const u16 {
        return self.flat[self.offsets[t]..self.offsets[t] + self.counts[t]];
    }
};

/// The whole binning pass from a plan: count from the cached ranges,
/// prefix, fill in draw order. bins.counts/offsets/flat are the host's.
pub fn buildBinsPlanned(
    plan: *const DrawPlan,
    cam: *const Camera,
    bins: *Bins,
) Bins.OutOfMarks!void {
    const ntx = tilesX(cam.w);
    bins.beginFrame();
    for (plan.ranges) |r| {
        if (r) |*rg| bins.countMark(rg, ntx);
    }
    try bins.build();
    for (plan.order) |id| {
        if (plan.ranges[id]) |*rg| bins.fillMark(id, rg, ntx);
    }
}

"#;

/// The 8-lane vector substrate — VERBATIM from mosaic.zig.
const ZIG_VEC_COMMON: &str = r#"// ---------------- the 8-lane pixel-batched renderer ----------------

const VL = 8; // lane count (AVX2 ymm / two wasm v128s)
const VF = @Vector(VL, f32);
const VB = @Vector(VL, bool);

inline fn vsplat(x: f32) VF {
    return @splat(x);
}

inline fn vsignbit(h: VF) VB {
    const bits = @as(@Vector(VL, u32), @bitCast(h));
    return (bits & @as(@Vector(VL, u32), @splat(0x80000000))) != @as(@Vector(VL, u32), @splat(0));
}

inline fn vtrue() VB {
    return @splat(true);
}

/// The vectorized stable quadratic — the scalar tree, lane for lane.
inline fn solveQuadVec(A: VF, h: VF, C: VF) struct { has: VB, t0: VF, t1: VF } {
    const zero = vsplat(0.0);
    const lin = -C / (vsplat(2.0) * h); // h==0 lanes: inf/NaN, masked next
    const lin_g = @select(f32, h == zero, zero, lin);
    const disc = h * h - A * C;
    const has_disc = disc >= zero;
    const s = @sqrt(@select(f32, has_disc, disc, zero));
    const q = -(h + @select(f32, vsignbit(h), -s, s)); // exact copysign
    const qz = q == zero;
    const r_a = @select(f32, A == zero, lin_g, q / A);
    const t1v = @select(f32, qz, zero, r_a);
    const t2v = @select(f32, qz, zero, C / q);
    const has = @select(bool, A == zero, h != zero, has_disc);
    return .{ .has = has, .t0 = @min(t1v, t2v), .t1 = @max(t1v, t2v) };
}

"#;

/// The CAPSULE/BOX vec substrate — VERBATIM from mosaic.zig (the
/// convex-union law lane-wise; the scalar path's bit-identity notes ride in
/// the doc comments).
const ZIG_VEC_CAPSULE: &str = r#"/// The z-slab'd quadric kinds (cylinder/cone/paraboloid/hyperboloid):
/// build the slab interval per lane (the scalar zSlab's rcp form, with
/// the dz==0 axis-parallel case select-sanitized — no NaN), then
/// solidTraceVec.
inline fn zSlabTraceVec(
    z0: f32,
    z1: f32,
    lz: VF,
    ldz: VF,
    A: VF,
    h: VF,
    C: VF,
) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const din = ldz == vsplat(0.0);
    const rcp = vsplat(1.0) / ldz; // +-inf on din lanes, masked next
    const v0 = vsplat(z0);
    const v1 = vsplat(z1);
    const ta = @select(f32, din, NEG_INF, (v0 - lz) * rcp);
    const tb = @select(f32, din, POS_INF, (v1 - lz) * rcp);
    const lo = @min(ta, tb);
    const hi = @max(ta, tb);
    // parallel-and-outside -> the empty interval (lo>hi everywhere)
    const oin = (lz >= v0) & (lz <= v1);
    const slo = @select(f32, din & oin, NEG_INF, lo);
    const shi = @select(f32, din & oin, POS_INF, hi);
    return solidTraceVec(A, h, C, slo, shi);
}

/// The box: the scalar 3-slab with per-axis reciprocals, the d==0
/// axis-parallel case select-sanitized (inside -> no clip, outside ->
/// miss), then the solidPick near/far rule.
/// The vectorized quadInside + solidPick, fused, per lane — the scalar
/// law verbatim (two branches for A<0, always-inside for A<0 & no
/// roots, the linear half-line for A==0). slab_lo/slab_hi are VALUES
/// (pass +-inf for the ellipsoid's no-slab case). Returns the visible t
/// or -inf (miss).
inline fn solidTraceVec(A: VF, h: VF, C: VF, slab_lo: VF, slab_hi: VF) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const zero = vsplat(0.0);
    const tru = vtrue();

    const rq = solveQuadVec(A, h, C);
    const an = A < zero;
    const az = A == zero;
    const hpos = h > zero;
    const lin = -C / (vsplat(2.0) * h);
    const lin_g = @select(f32, h == zero, zero, lin);

    // interval A (see the scalar quadInside):
    //   A>0 & roots : [t0, t1]      A<0 & roots : [-inf, t0]
    //   A<0 & !roots: [-inf, +inf]  A==0 & h!=0 : h>0 ? [-inf,tr] : [tr,+inf]
    //   A==0 & h==0 : C<0 ? [-inf,+inf] : empty
    //   A>0 & !roots: empty
    const a_lo = @select(f32, az, @select(f32, hpos, NEG_INF, lin_g), @select(f32, an, NEG_INF, rq.t0));
    const a_hi = @select(f32, az, @select(f32, hpos, lin_g, POS_INF), @select(f32, an, @select(f32, rq.has, rq.t0, POS_INF), rq.t1));
    const a_ok = @select(bool, az, @select(bool, h == zero, C < zero, h != zero), @select(bool, an, tru, rq.has));
    // interval B: A<0 & roots only: [t1, +inf]
    const b_lo = rq.t1;
    const b_ok = an & rq.has;

    // clip both to the slab, then solidPick (segment A first, then B)
    const A_lo = @max(a_lo, slab_lo);
    const A_hi = @min(a_hi, slab_hi);
    const A_ok = a_ok & (A_lo <= A_hi);
    const B_lo = @max(b_lo, slab_lo);
    const B_hi = slab_hi; // B is [t1, +inf): only the slab clips the top
    const B_ok = b_ok & (B_lo <= B_hi);

    const A_behind = A_hi <= NEAR;
    const A_entry = (~A_behind) & (A_lo > NEAR) & (A_lo <= FAR);
    const A_exit = (~A_behind) & (~A_entry) & (A_hi <= FAR);
    const t_A = @select(f32, A_lo > NEAR, A_lo, A_hi);
    const B_behind = B_hi <= NEAR;
    const B_entry = (~B_behind) & (B_lo > NEAR) & (B_lo <= FAR);
    const B_exit = (~B_behind) & (~B_entry) & (B_hi <= FAR);
    const t_B = @select(f32, B_lo > NEAR, B_lo, B_hi);

    const hit_A = A_ok & (~A_behind) & (A_entry | A_exit);
    const hit_B = B_ok & (~B_behind) & (B_entry | B_exit);
    return @select(f32, hit_A, t_A, @select(f32, hit_B, t_B, NEG_INF));
}

/// The z-slab'd quadric kinds (cylinder/cone/paraboloid/hyperboloid):
/// build the slab interval per lane (the scalar zSlab's rcp form, with
/// the dz==0 axis-parallel case select-sanitized — no NaN), then
/// solidTraceVec.
/// v72: the capsule, lane-wise — the scalar convex-union law verbatim:
/// cylinder piece (the solidTraceVec interval selects, clipped to the
/// z-slab) ∪ two cap spheres (solveQuadVec each), then
/// T_in = min(entries), T_out = max(exits), then the near/far pick.
/// Bit-identity notes vs the scalar path: (a) empty pieces map to
/// (+inf entry, -inf exit) so min/max skip them, exactly like the
/// scalar's "only update on a real piece"; (b) the az & h==0 & C<0
/// cylinder lane yields [0,+inf) here vs (-inf,+inf) in quadInside —
/// provably invisible: that lane needs dx==dy==0 AND lx==ly==0 (a
/// ray exactly ON the axis), and there the slab bounds / cap spheres
/// dominate both T_in and T_out (the [0 vs -inf] lower end is either
/// clipped by the slab or below S_NEAR on both paths — the boundary
/// decision is identical). G7 pins the whole contract byte-for-byte
/// over capsule-bearing scenes.
inline fn capsuleTraceVec(
    k0: f32,
    z0: f32,
    z1: f32,
    lx: VF,
    ly: VF,
    lz: VF,
    ldx: VF,
    ldy: VF,
    ldz: VF,
) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const zero = vsplat(0.0);
    const one = vsplat(1.0);
    const kv = vsplat(k0);

    // --- the cylinder piece (the solidTraceVec select trees verbatim) ---
    const Ac = kv * (ldx * ldx + ldy * ldy);
    const hc = kv * (lx * ldx + ly * ldy);
    const Cc = kv * (lx * lx + ly * ly) - one;
    const din = ldz == zero;
    const rcp = one / ldz; // +-inf on din lanes, masked next
    const v0 = vsplat(z0);
    const v1 = vsplat(z1);
    const ta = @select(f32, din, NEG_INF, (v0 - lz) * rcp);
    const tb = @select(f32, din, POS_INF, (v1 - lz) * rcp);
    const lo = @min(ta, tb);
    const hi = @max(ta, tb);
    const oin = (lz >= v0) & (lz <= v1);
    const slo = @select(f32, din & oin, NEG_INF, lo);
    const shi = @select(f32, din & oin, POS_INF, hi);

    const rq = solveQuadVec(Ac, hc, Cc);
    const an = Ac < zero; // never true (A >= 0) — kept for tree parity
    const az = Ac == zero;
    const hpos = hc > zero;
    const lin = -Cc / (vsplat(2.0) * hc);
    const lin_g = @select(f32, hc == zero, zero, lin);
    const a_lo = @select(f32, az, @select(f32, hpos, NEG_INF, lin_g), rq.t0);
    const a_hi = @select(f32, az, @select(f32, hpos, lin_g, POS_INF), @select(f32, an, @select(f32, rq.has, rq.t0, POS_INF), rq.t1));
    const a_ok = @select(bool, az, @select(bool, hc == zero, Cc < zero, hc != zero), @select(bool, an, vtrue(), rq.has));
    const c_lo = @max(a_lo, slo);
    const c_hi = @min(a_hi, shi);
    const c_ok = a_ok & (c_lo <= c_hi);

    // --- the two cap spheres (A > 0 strictly: has ? [t0,t1] : empty) ---
    const d2 = ldx * ldx + ldy * ldy + ldz * ldz;
    const Ad = kv * d2;
    // z0 end
    const oz0 = lz - v0;
    const r0 = solveQuadVec(Ad, kv * (lx * ldx + ly * ldy + oz0 * ldz), kv * (lx * lx + ly * ly + oz0 * oz0) - one);
    // z1 end
    const oz1 = lz - v1;
    const r1 = solveQuadVec(Ad, kv * (lx * ldx + ly * ldy + oz1 * ldz), kv * (lx * lx + ly * ly + oz1 * oz1) - one);

    // --- the convex-union interval (empty pieces neutralized) ---
    const INF_LO = POS_INF;
    const INF_HI = NEG_INF;
    const t_in = @min(
        @select(f32, c_ok, c_lo, INF_LO),
        @min(
            @select(f32, r0.has, r0.t0, INF_LO),
            @select(f32, r1.has, r1.t0, INF_LO),
        ),
    );
    const t_out = @max(
        @select(f32, c_ok, c_hi, INF_HI),
        @max(
            @select(f32, r0.has, r0.t1, INF_HI),
            @select(f32, r1.has, r1.t1, INF_HI),
        ),
    );
    const valid = t_in <= t_out;
    const behind = t_out <= NEAR;
    const entry = (~behind) & (t_in > NEAR) & (t_in <= FAR);
    const exit = (~behind) & (~entry) & (t_out <= FAR);
    const t = @select(f32, t_in > NEAR, t_in, t_out);
    return @select(f32, valid & (~behind) & (entry | exit), t, NEG_INF);
}

/// Render one tile with the 8-lane pixel batcher. BIT-IDENTICAL to
/// renderTile (G7); the list walk, glow order and first-wins tie-break
/// are the scalar contract verbatim.
pub fn renderTileVec(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    st: ?*Stats,
) void {
    renderTileVecCore(tab, prep, cam, tx, ty, list, out, 0, 0, cam.w, st);
}

/// v76: the PACKED-TILE store of the 8-lane loop — the form the ABI
/// oracle renders through (row-major npx*npy Hit rows within the tile;
/// the same (ox, oy, stride) split renderTileCore gives the scalar
/// path). The lila_mosaic bridge could not use renderTileVec before
/// this: its full-frame store demands a w*h Hit buffer the bridge's
/// ledger forbids, so the v74 oracle ran the SCALAR packed path —
/// measured 1.26x-2.96x the vec cost (bench_mosaic_abi, this sandbox).
/// BIT-IDENTICAL to renderTilePacked: same rays, same trees, lane-wise —
/// pinned by the analytic gate's packed-vec leg over the mixed + dense
/// scenes, and cross-checked THROUGH the ABI by test_mosaic_abi's A4
/// (the vec bridge against the module's scalar renderTilePacked, byte
/// for byte, every tile).
"#;

/// The BOX's vec solve — VERBATIM from mosaic.zig (the 3-slab, the
/// select-sanitized axis-parallel law).
const ZIG_VEC_BOX: &str = r#"/// The box: the scalar 3-slab with per-axis reciprocals, the d==0
/// axis-parallel case select-sanitized (inside -> no clip, outside ->
/// miss), then the solidPick near/far rule.
inline fn boxTraceVec(
    k0: f32,
    k1: f32,
    k2: f32,
    lx: VF,
    ly: VF,
    lz: VF,
    ldx: VF,
    ldy: VF,
    ldz: VF,
) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const one = vsplat(1.0);
    var miss: VB = @splat(false);
    var lo = NEG_INF;
    var hi = POS_INF;
    // x axis
    {
        const d = ldx * vsplat(k0);
        const o = lx * vsplat(k0);
        const din = d == vsplat(0.0);
        const oin = (o >= -one) & (o <= one);
        miss = miss | (din & (~oin));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    // y axis
    {
        const d = ldy * vsplat(k1);
        const o = ly * vsplat(k1);
        const din = d == vsplat(0.0);
        const oin = (o >= -one) & (o <= one);
        miss = miss | (din & (~oin));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    // z axis
    {
        const d = ldz * vsplat(k2);
        const o = lz * vsplat(k2);
        const din = d == vsplat(0.0);
        const oin = (o >= -one) & (o <= one);
        miss = miss | (din & (~oin));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    const overlap = (lo <= hi) & (~miss);
    const behind = hi <= NEAR;
    const entry = (~behind) & (lo > NEAR) & (lo <= FAR);
    const exit = (~behind) & (~entry) & (hi <= FAR);
    const t = @select(f32, lo > NEAR, lo, hi);
    return @select(f32, overlap & (~behind) & (entry | exit), t, NEG_INF);
}

/// v72: the capsule, lane-wise — the scalar convex-union law verbatim:
/// cylinder piece (the solidTraceVec interval selects, clipped to the
/// z-slab) ∪ two cap spheres (solveQuadVec each), then
/// T_in = min(entries), T_out = max(exits), then the near/far pick.
/// Bit-identity notes vs the scalar path: (a) empty pieces map to
/// (+inf entry, -inf exit) so min/max skip them, exactly like the
/// scalar's "only update on a real piece"; (b) the az & h==0 & C<0
/// cylinder lane yields [0,+inf) here vs (-inf,+inf) in quadInside —
/// provably invisible: that lane needs dx==dy==0 AND lx==ly==0 (a
/// ray exactly ON the axis), and there the slab bounds / cap spheres
/// dominate both T_in and T_out (the [0 vs -inf] lower end is either
/// clipped by the slab or below S_NEAR on both paths — the boundary
/// decision is identical). G7 pins the whole contract byte-for-byte
/// over capsule-bearing scenes.
"#;

fn zig_solid_trace_vec_sphere(sphere: bool) -> String {
    if !sphere {
        return String::new();
    }
    r#"/// The SPHERE's vectorized solve — the generic solidTraceVec with the
/// archetype's comptime facts applied (L2):
///   * slab = +-inf (self-bounded): the @max/@min clip stays (NaN parity —
///     @max(NaN, -inf) = -inf is a defined Zig semantic the generic relies
///     on, and the 2 ops are noise);
///   * A < 0 never happens (A = k*(dx^2+dy^2+dz^2) >= 0 for k > 0), and a
///     NaN A compares false — which IS the not-taken arm hardcoded here —
///     so the two-nappe interval B and its selects never exist. Bit-exact
///     against the generic tree on every input, proven by RG1's
///     randomized + adversarial battery.
inline fn solidTraceVecSphere(A: VF, h: VF, C: VF) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const zero = vsplat(0.0);

    const rq = solveQuadVec(A, h, C);
    const az = A == zero;
    const hpos = h > zero;
    const lin = -C / (vsplat(2.0) * h);
    const lin_g = @select(f32, h == zero, zero, lin);

    // interval A (the scalar quadInside's law, the not-A<0 arm verbatim):
    //   A>0 & roots : [t0, t1]      A==0 & h!=0 : h>0 ? [-inf,tr] : [tr,+inf]
    //   A>0 & !roots: empty         A==0 & h==0 : C<0 ? [-inf,+inf] : empty
    const a_lo = @select(f32, az, @select(f32, hpos, NEG_INF, lin_g), rq.t0);
    const a_hi = @select(f32, az, @select(f32, hpos, lin_g, POS_INF), rq.t1);
    const a_ok = @select(bool, az, @select(bool, h == zero, C < zero, h != zero), rq.has);

    // clip to the +-inf slab (exact identities, kept for NaN parity)
    const A_lo = @max(a_lo, NEG_INF);
    const A_hi = @min(a_hi, POS_INF);
    const A_ok = a_ok & (A_lo <= A_hi);

    const A_behind = A_hi <= NEAR;
    const A_entry = (~A_behind) & (A_lo > NEAR) & (A_lo <= FAR);
    const A_exit = (~A_behind) & (~A_entry) & (A_hi <= FAR);
    const t_A = @select(f32, A_lo > NEAR, A_lo, A_hi);

    const hit_A = A_ok & (~A_behind) & (A_entry | A_exit);
    return @select(f32, hit_A, t_A, NEG_INF);
}

"#
    .to_string()
}

fn zig_style_consts(m: &RenderManifest) -> String {
    let st = m.style.as_ref().expect("style_kernel implies style");
    let mut s = String::new();
    if let LightKind::Cel(_) = &st.light {
        s.push_str(&format!(
r#"// ---------------- the style plane (S6-S10) ----------------
// S7: the BAKED sun — the declared integer direction, normalized in f64 at
// synthesis, rounded ONCE to f32 (the rounding is written into
// render_manifest.json; there is no runtime light load). PUB: the gate and
// hosts cross-pin these against the manifest.
pub const SUN_X: f32 = {sx};
pub const SUN_Y: f32 = {sy};
pub const SUN_Z: f32 = {sz};
"#,
            sx = f32_lit(st.sun[0]),
            sy = f32_lit(st.sun[1]),
            sz = f32_lit(st.sun[2]),
        ));
        match &st.light {
            LightKind::Cel(ts) if ts.len() == 1 => {
                // the SINGLE-BAND form — the shipped v78 text VERBATIM (the
                // 2-band law; the multi-band law's N=1 case, byte-identical
                // emission so the single-band fixtures never drift)
                s.push_str(&format!(
r#"// S6: the squared cel threshold. The sign guard is LOAD-BEARING: tau > 0
// makes back-facing normals pass the squared test ((N.L)^2 >= tau^2 has
// solutions N.L <= -tau); `nl > 0.0` kills them. TAU_SQ is the comptime
// f32 product (deterministic everywhere; RG3 measures the band edge
// against the direct `nl >= tau` reference).
pub const TAU: f32 = {tau};
pub const TAU_SQ: f32 = TAU * TAU;
"#,
                    tau = f32_lit(st.tau),
                ));
            }
            LightKind::Cel(ts) => {
                // v79 wave 3 — MULTI-BAND: the descending squared chain.
                // CEL_T/CEL_TSQ are PUB (the gate cross-pins them); the
                // chain itself is emitted in the kernel (unrolled).
                let t_list = ts.iter().map(|t| f32_lit(*t)).collect::<Vec<_>>().join(", ");
                let sq_list = ts
                    .iter()
                    .enumerate()
                    .map(|(i, _)| format!("CEL_T[{}] * CEL_T[{}]", i, i))
                    .collect::<Vec<_>>().join(", ");
                s.push_str(&format!(
r#"// S6 (v79 MULTI-BAND): the {nb} thresholds, ascending. THE LAW: lum = 0
// below t0 (or nl <= 0); lum = t_k inside band k (mid bands SNAP to their
// floor threshold — the toon step); lum = nl in the TOP band (continuous).
// Every band test is the squared form (nl*nl >= CEL_TSQ[k]) behind the
// SAME sign guard (nl > 0) — the load-bearing back-face killer. CEL_TSQ's
// elements are comptime f32 products (deterministic everywhere; RG3w3
// measures the band edges against the direct `nl >= t_k` reference).
pub const CEL_N: usize = {n};
pub const CEL_T: [CEL_N]f32 = .{{ {t_list} }};
pub const CEL_TSQ: [CEL_N]f32 = .{{ {sq_list} }};
"#,
                    nb = ts.len() + 1,
                    n = ts.len(),
                    t_list = t_list,
                    sq_list = sq_list,
                ));
            }
            LightKind::Flat => unreachable!("cel consts under flat light"),
        }
    }
    if let Some(f) = &st.fog {
        s.push_str(&format!(
r#"// S9 (v79): the FOG blend — the WINNER's depth t mixes the whole winner
// color (style + additive glow) toward the fog color; f clamps to [0, 1]
// (beyond end = full fog). FOG_INV is 1/(end-start) computed in f64 at
// synthesis and rounded ONCE to f32 (the S7 law). The no-winner emission
// branch (pure glow) is deliberately UNFOGGED (the additive accumulation
// has no single depth — "lights in the mist"). PUB: the gate cross-pins.
pub const FOG_R: f32 = {fr};
pub const FOG_G: f32 = {fg};
pub const FOG_B: f32 = {fb};
pub const FOG_START: f32 = {fs};
pub const FOG_END: f32 = {fe};
pub const FOG_INV: f32 = {fi};
"#,
            fr = f32_lit(f.r),
            fg = f32_lit(f.g),
            fb = f32_lit(f.b),
            fs = f32_lit(f.start),
            fe = f32_lit(f.end),
            fi = f32_lit(f.inv),
        ));
    }
    if let Some(q) = st.quantize {
        s.push_str(&format!(
r#"// S10 (v79): the OUTPUT POSTERIZE — gr/gg/gb snap to
// round(c * QUANT_SCALE) / QUANT_SCALE as the LAST kernel step (after
// fog); alpha is NEVER quantized (coverage law). Applies to every pixel
// the kernel writes (winner AND the pure-glow branch). PUB: cross-pinned.
pub const QUANT_LEVELS: u32 = {q};
pub const QUANT_SCALE: f32 = {qs};
"#,
            q = q,
            qs = f32_lit((q - 1) as f32),
        ));
    }
    if let Some(lut) = &st.ramp {
        s.push_str(&format!(
"\n// S8: the ramp LUT — slope-sized at synthesis (n = 1 + max|slope|*256,\n// clamped [64,1024]), entries are EXACT (v/255.0) f32 floats (the glow-arm\n// quantization form), domain clamped [0,1], ONE read + one lerp.\nconst RAMP_N = {n};\n",
            n = lut.n
        ));
        s.push_str(&lut_array("RAMP_R", &lut.r));
        s.push_str(&lut_array("RAMP_G", &lut.g));
        s.push_str(&lut_array("RAMP_B", &lut.b));
        s.push_str(
r#"
inline fn rampLookup(lut: *const [RAMP_N]f32, x: f32) f32 {
    const xc = @max(@min(x, 1.0), 0.0);
    const fi = xc * @as(f32, RAMP_N - 1);
    const fl = @floor(fi);
    const idx0: usize = if (fl >= @as(f32, RAMP_N - 1)) RAMP_N - 2 else @intFromFloat(fl);
    const fr = fi - @as(f32, @floatFromInt(idx0));
    const a = lut[idx0];
    const b = lut[idx0 + 1];
    return a + (b - a) * fr;
}

inline fn rampR(x: f32) f32 {
    return rampLookup(&RAMP_R, x);
}
inline fn rampG(x: f32) f32 {
    return rampLookup(&RAMP_G, x);
}
inline fn rampB(x: f32) f32 {
    return rampLookup(&RAMP_B, x);
}
"#,
        );
    }
    s.push('\n');
    s
}

fn zig_vec_core(m: &RenderManifest, sphere: bool, glow: bool, capsule: bool, boxk: bool, style_kernel: bool) -> String {
    let single_solid_sphere = sphere && !capsule && !boxk;
    let has_lut = m
        .style
        .as_ref()
        .filter(|s| s.emits_kernel())
        .and_then(|s| s.ramp.as_ref())
        .is_some();
    let mut s = String::with_capacity(20 * 1024);
    s.push_str(
r#"/// v76 form: the PACKED-TILE store of the 8-lane loop — the ABI oracle
/// render's entry (row-major npx*npy Hit rows within the tile).
pub fn renderTilePackedVec(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit, // len >= min(TILE, w-px0) * min(TILE, h-py0)
    st: ?*Stats,
) void {
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    renderTileVecCore(tab, prep, cam, tx, ty, list, out, px0, py0, npx, st);
}

/// The one 8-lane tile renderer core, SPECIALIZED for this manifest
/// (S5: only the declared arms exist; the 9-way kind switch never does).
/// v78: the KIND-PLANE PASS SPLIT — the glow plane and the solid race are
/// provably state-disjoint inside one list walk (glow rows never skip:
/// t_base = -1e30; never touch best_t; add in list order), so walking the
/// SAME list once per plane reproduces the unified loop byte-for-byte
/// (RG1 pins it on every scene x camera) with a HALF-SIZE loop body — the
/// fused two-arm body cost ~11% per visit in pure codegen (the v78 bench
/// finding: single-arm parity 0.997x, two-arm 1.11x, identical inputs).
/// Stats semantics preserved: visited counts every entry once (the glow
/// pass walks the whole list), skipped/rejected/solid_* count in the pass
/// whose arm owns them.
fn renderTileVecCore(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    ox: u32,
    oy: u32,
    stride: u32,
    st: ?*Stats,
) void {
    @setFloatMode(.strict);
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    const npy = @min(MOSAIC_TILE, cam.h - py0);
"#,
    );
    if sphere || capsule || boxk {
        s.push_str(
r#"    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
"#,
        );
    }
    s.push_str(
r#"    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const one = vsplat(1.0);

    var py: u32 = 0;
    while (py < npy) : (py += 1) {
        const y = py0 + py;
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        var gx: u32 = 0;
        while (gx * VL < npx) : (gx += 1) {
            const px_base = gx * VL;
            // per-lane ray dirs (out-of-frame lanes repeat the last
            // in-frame pixel: deterministic, their results are dropped)
            var dxs: [VL]f32 = undefined;
            var dys: [VL]f32 = undefined;
            var valid: [VL]bool = undefined;
            var lane: u32 = 0;
            while (lane < VL) : (lane += 1) {
                const x = px0 + px_base + lane;
                const xc = @min(x, cam.w - 1);
                dxs[lane] = -cam.ut + du * (@as(f32, @floatFromInt(xc)) + 0.5);
                dys[lane] = v;
                valid[lane] = x < cam.w;
            }
            const dxv: VF = dxs;
            const dyv: VF = dys;
            const dzv = one;
            const inv_d2v = one / (dxv * dxv + dyv * dyv + one);
"#,
    );
    if sphere {
        s.push_str("            // v71: 1/|d| for the front-to-back skip (per lane)\n            const rcp_dv = one / @sqrt(dxv * dxv + dyv * dyv + one);\n\n");
        s.push_str("            var best_t = POS_INF;\n            var best_id: @Vector(VL, u32) = @splat(NO_HIT);\n");
    }
    if glow {
        s.push_str(
r#"            var glow_gr = vsplat(0.0);
            var glow_gg = vsplat(0.0);
            var glow_gb = vsplat(0.0);
            var glow_ga = vsplat(0.0);
"#,
        );
    }
    if glow {
        s.push_str(
r#"
            // ---- pass 1: the emission plane (glow adds in list order) ----
            for (list) |id| {
                const p = &prep[id];
                if (st) |s| s.visited += VL;
                if (tab.cold[id].kind != .glow) continue;
                // world-frame reject (the kernel reads tca/dmin2; a miss
                // contributes exactly 0 — skipping the arm is the same 0)
                const ocx = vsplat(p.ocx);
                const ocy = vsplat(p.ocy);
                const ocz = vsplat(p.ocz);
                const tcav = ocx * dxv + ocy * dyv + ocz * dzv;
                const dmin2v = vsplat(p.oc2) - tcav * tcav * inv_d2v;
                const alive = dmin2v <= vsplat(p.rb2);
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.rejected += @reduce(.Add, @select(u32, alive, z32, o32));
                }
                if (!@reduce(.Or, alive)) continue;
                const cl = &tab.cold[id];
                // the kernel, the scalar tree lane-wise (VERBATIM)
                const tt = tcav * inv_d2v;
                const clamp_lo = tt < NEAR;
                const clamp_hi = tt > FAR;
                const tt_c = @select(f32, clamp_lo, NEAR, @select(f32, clamp_hi, FAR, tt));
                const rx = ocx - tt_c * dxv;
                const ry = ocy - tt_c * dyv;
                const rz = ocz - tt_c * dzv;
                const dd_c = rx * rx + ry * ry + rz * rz;
                const dd = @select(f32, clamp_lo | clamp_hi, dd_c, dmin2v);
                var a = one - dd * vsplat(cl.k1);
                a = @select(f32, a < vsplat(0.0), vsplat(0.0), a);
                a = a * a;
                const r = vsplat(@as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0));
                const g = vsplat(@as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0));
                const b = vsplat(@as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0));
                const al = vsplat(@as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0));
                glow_gr += a * r;
                glow_gg += a * g;
                glow_gb += a * b;
                glow_ga += a * al;
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.glow_adds += @reduce(.Add, @select(u32, a > vsplat(0.0), o32, z32));
                }
            }
"#,
        );
    }
    if sphere || capsule || boxk {
        s.push_str("            // ---- pass 2: the solid race (the tie law's order, verbatim) ----\n            for (list) |id| {\n                const p = &prep[id];\n");
        if glow {
            s.push_str("                if (tab.cold[id].kind == .glow) continue;\n");
        } else {
            s.push_str("                if (st) |s| s.visited += VL;\n");
        }
        s.push_str(
r#"                // v71 front-to-back skip, per lane — all-lanes-skip required
                // to continue (a lane that would skip but solves anyway
                // cannot win — the skip is provably conservative)
                const t_lo_v = vsplat(p.t_base) * rcp_dv;
                const skip_v = t_lo_v > best_t * vsplat(MOSAIC_SKIP_R) + vsplat(MOSAIC_SKIP_A);
                if (@reduce(.And, skip_v)) {
                    if (st) |s| s.skipped += VL;
                    continue;
                }
                // world-frame reject
                const ocx = vsplat(p.ocx);
                const ocy = vsplat(p.ocy);
                const ocz = vsplat(p.ocz);
                const tcav = ocx * dxv + ocy * dyv + ocz * dzv;
                const dmin2v = vsplat(p.oc2) - tcav * tcav * inv_d2v;
                const alive = dmin2v <= vsplat(p.rb2);
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.rejected += @reduce(.Add, @select(u32, alive, z32, o32));
                }
                if (!@reduce(.Or, alive)) continue;
                const cl = &tab.cold[id];
                if (st) |s| s.solid_traces += VL;
                // rotate the 8 dirs into local — the ident fast path is
                // DATA-DRIVEN (sphere rows are EXACTLY identity (S2/L4);
                // capsule/box rows carry real rotations and take the
                // rotation path)
                var ldx: VF = undefined;
                var ldy: VF = undefined;
                var ldz: VF = undefined;
                if (p.ident != 0) {
                    ldx = dxv;
                    ldy = dyv;
                    ldz = dzv;
                } else {
                    ldx = vsplat(p.r0x) * dxv + vsplat(p.r0y) * dyv + vsplat(p.r0z) * dzv;
                    ldy = vsplat(p.r1x) * dxv + vsplat(p.r1y) * dyv + vsplat(p.r1z) * dzv;
                    ldz = vsplat(p.r2x) * dxv + vsplat(p.r2y) * dyv + vsplat(p.r2z) * dzv;
                }
                const lx = vsplat(p.lx);
                const ly = vsplat(p.ly);
                const lz = vsplat(p.lz);
"#,
        );
        if single_solid_sphere {
            s.push_str(
r#"                // S5+S1: the ONLY solid arm (the manifest's sphere class);
                // k = k0 = k1 = k2 (identical bits at pack) — ONE splat
                // feeds the verbatim generic tree
                const t_cand: VF = blk: {
                    const k = vsplat(cl.k0);
                    break :blk solidTraceVecSphere(
                        k * ldx * ldx + k * ldy * ldy + k * ldz * ldz,
                        k * lx * ldx + k * ly * ldy + k * lz * ldz,
                        k * lx * lx + k * ly * ly + k * lz * lz - one,
                    );
                };
"#,
            );
        } else {
            s.push_str(
r#"                // S5: the DECLARED solid arms only — the wave-2 solves are
                // the generic vec arms VERBATIM (the box skips every
                // quadratic root-find: 3 slabs, no solveQuad — the per-visit
                // win over the generic 9-way switch)
                const t_cand: VF = switch (cl.kind) {
                    .ellipsoid => blk: {
                        const k = vsplat(cl.k0);
                        break :blk solidTraceVecSphere(
                            k * ldx * ldx + k * ldy * ldy + k * ldz * ldz,
                            k * lx * ldx + k * ly * ldy + k * lz * ldz,
                            k * lx * lx + k * ly * ly + k * lz * lz - one,
                        );
                    },
"#,
            );
            if boxk {
                s.push_str("                    .box => boxTraceVec(cl.k0, cl.k1, cl.k2, lx, ly, lz, ldx, ldy, ldz),\n");
            }
            if capsule {
                s.push_str("                    .capsule => capsuleTraceVec(cl.k0, cl.z0, cl.z1, lx, ly, lz, ldx, ldy, ldz),\n");
            }
            s.push_str(
r#"                    else => unreachable, // a foreign resident kind cannot exist
                };
"#,
            );
        }
        s.push_str(
r#"                // min-hit update: strict <, first-listed wins ties — and
                // ONLY real hits participate (t_cand = -inf is the miss
                // marker)
                const better = (t_cand < best_t) & (t_cand > NEG_INF);
                const idv: @Vector(VL, u32) = @splat(id);
                best_t = @select(f32, better, t_cand, best_t);
                best_id = @select(u32, better, idv, best_id);
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.solid_hits += @reduce(.Add, @select(u32, better, o32, z32));
                }
            }

            // store the lanes (vectors -> arrays for runtime indexing)
            const bt_arr: [VL]f32 = best_t;
            const bid_arr: [VL]u32 = best_id;
"#,
        );
    }
    if glow {
        s.push_str(
r#"            const gr_arr: [VL]f32 = glow_gr;
            const gg_arr: [VL]f32 = glow_gg;
            const gb_arr: [VL]f32 = glow_gb;
            const ga_arr: [VL]f32 = glow_ga;
"#,
        );
    }
    s.push_str(
r#"            lane = 0;
            while (lane < VL) : (lane += 1) {
                if (!valid[lane]) continue;
                const x = px0 + px_base + lane;
                const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
                slot.* = .{ .t = -1.0, .id = NO_HIT, .zq = 0 };
"#,
    );
    if sphere || capsule || boxk {
        s.push_str(
r#"                const bt: f32 = bt_arr[lane];
                if (bt > MOSAIC_S_NEAR and bt <= MOSAIC_S_FAR) {
                    const bid = bid_arr[lane];
"#,
        );
        if single_solid_sphere {
            s.push_str(
r#"                    // v78: the winner's normal comes STRAIGHT from the vec
                    // solve's t — the per-winner-pixel scalar re-trace is
                    // gone. The G7 law pins the vec t bit-identical to the
                    // scalar tree's t (same tree, lane-wise; RG1's
                    // full-frame compare of slot.t itself is the standing
                    // proof), and a sphere's normal needs NO detail code —
                    // so the scalar solve was ~25% of the whole kernel for
                    // zero information. The tree below is shadeNormal's
                    // verbatim (same association, same bits), fed t = bt.
                    const n = shadeNormalSphereFromT(&tab.cold[bid], &prep[bid], dxs[lane], dys[lane], 1.0, bt);
"#,
            );
        } else {
            s.push_str(
r#"                    // the scalar re-trace for the winner's detail + normal —
                    // the SAME trees (the G7 law; this orelse is the
                    // runtime assert). Capsule/box normals need the DETAIL
                    // code (which cap/slab/face); spheres in a mixed
                    // manifest keep the same re-trace path.
                    const ldx = prep[bid].r0x * dxs[lane] + prep[bid].r0y * dys[lane] + prep[bid].r0z;
                    const ldy = prep[bid].r1x * dxs[lane] + prep[bid].r1y * dys[lane] + prep[bid].r1z;
                    const ldz = prep[bid].r2x * dxs[lane] + prep[bid].r2y * dys[lane] + prep[bid].r2z;
                    const tr = tracePrim(&tab.cold[bid], prep[bid].lx, prep[bid].ly, prep[bid].lz, ldx, ldy, ldz).?;
                    const n = shadeNormal(&tab.cold[bid], &prep[bid], dxs[lane], dys[lane], 1.0, tr);
"#,
            );
        }
        s.push_str(
r#"                    slot.t = bt;
                    slot.id = bid;
                    slot.zq = @intFromFloat(@floor(bt / MOSAIC_EPS));
                    slot.nx = n[0];
                    slot.ny = n[1];
                    slot.nz = n[2];
"#,
        );
        if style_kernel {
            let st = m.style.as_ref().expect("style_kernel implies style");
            let is_flat = matches!(st.light, LightKind::Flat);
            let is_multiband = match &st.light {
                LightKind::Cel(ts) => ts.len() > 1,
                LightKind::Flat => false,
            };
            // the LIGHT preamble: single-band (the v78 text VERBATIM),
            // multi-band (the descending else-if chain behind the sign
            // guard), or flat (none at all — the unlit-albedo law)
            let light_decl: String = if is_flat {
                "                    // S6-flat: the FLAT law — the UNLIT albedo (no light\n                    // response; the ramp is inert under flat by contract)\n".to_string()
            } else if is_multiband {
                let ts = match &st.light {
                    LightKind::Cel(ts) => ts,
                    LightKind::Flat => unreachable!(),
                };
                // the chain, inside the sign guard:
                //   top band (nl >= t_{N-1}): lum = nl (continuous)
                //   mid bands: DESCENDING else-if — the band's floor threshold
                //   (the else-if is LOAD-BEARING: separate ifs would let a
                //   lower band's true test overwrite the higher band's pick)
                let mut chain = String::from("                    if (nl > 0.0) {\n");
                chain.push_str(&format!(
                    "                        if (nl * nl >= CEL_TSQ[CEL_N - 1]) {{\n                            lum_v = nl; // the TOP band stays continuous\n                        }} else {{\n"
                ));
                for k in (0..ts.len() - 1).rev() {
                    if k == ts.len() - 2 {
                        chain.push_str(&format!(
                            "                            if (nl * nl >= CEL_TSQ[{k}]) {{ lum_v = CEL_T[{k}]; }}\n",
                            k = k
                        ));
                    } else {
                        chain.push_str(&format!(
                            "                            else if (nl * nl >= CEL_TSQ[{k}]) {{ lum_v = CEL_T[{k}]; }}\n",
                            k = k
                        ));
                    }
                }
                chain.push_str("                        }\n                    }\n");
                format!(
                    "                    const nl = n[0] * SUN_X + n[1] * SUN_Y + n[2] * SUN_Z;\n                    // S6 (v79 MULTI-BAND): the descending squared chain behind\n                    // the SIGN GUARD (nl > 0 — load-bearing: back-facing\n                    // normals pass the squared tests) — mid bands SNAP to\n                    // their floor threshold (the toon step), the TOP band\n                    // stays continuous (the N=1 case is the shipped 2-band)\n                    var lum_v: f32 = 0.0;\n{chain}                    const lum: f32 = lum_v;\n",
                    chain = chain
                )
            } else {
                // single-band: the v78 text VERBATIM
                "                    const nl = n[0] * SUN_X + n[1] * SUN_Y + n[2] * SUN_Z;\n                    // S6: the squared threshold + the sign guard (tau > 0\n                    // makes back-facing normals pass the squared test — the\n                    // guard kills them; it is load-bearing)\n                    const lit = (nl > 0.0) and (nl * nl >= TAU_SQ);\n                    const lum: f32 = if (lit) nl else 0.0;\n".to_string()
            };
            let kern = |i: usize| -> String {
                if is_flat {
                    // flat: the albedo directly (the ramp is inert)
                    "1.0".to_string()
                } else if has_lut {
                    format!("{}(lum)", ["rampR", "rampG", "rampB"][i])
                } else {
                    "lum".to_string()
                }
            };
            let glow_add = |arr: &str| -> String {
                if glow {
                    format!(" + {}[lane]", arr)
                } else {
                    String::new()
                }
            };
            let ga = if glow { "pa + ga_arr[lane]".to_string() } else { "pa".to_string() };
            // S9 fog (winner branch only — the surface law)
            let fog_lines = if st.fog.is_some() {
                "                    // S9: the fog blend — the WINNER's depth (bt) mixes the whole\n                    // winner color (style + glow) toward the fog color; the clamp is\n                    // [0,1] (beyond end = full fog, before start = untouched)\n                    const fog_f = @max(@min((bt - FOG_START) * FOG_INV, 1.0), 0.0);\n                    slot.gr = slot.gr + (FOG_R - slot.gr) * fog_f;\n                    slot.gg = slot.gg + (FOG_G - slot.gg) * fog_f;\n                    slot.gb = slot.gb + (FOG_B - slot.gb) * fog_f;\n".to_string()
            } else {
                String::new()
            };
            // S10 quantize (the LAST step, both branches; alpha never)
            let quant_lines = if st.quantize.is_some() {
                "                    // S10: the output posterize — the LAST kernel step (after\n                    // fog); alpha is NEVER quantized (coverage law)\n                    slot.gr = @round(slot.gr * QUANT_SCALE) / QUANT_SCALE;\n                    slot.gg = @round(slot.gg * QUANT_SCALE) / QUANT_SCALE;\n                    slot.gb = @round(slot.gb * QUANT_SCALE) / QUANT_SCALE;\n".to_string()
            } else {
                String::new()
            };
            s.push_str(&format!(
r#"                    // ---- the fused style kernel (the STYLE plane: S6-S10) ----
                    // Geometry above is byte-identical to the oracle (RG1);
                    // gr..ga become the FUSED final color — style(winner) +
                    // additive glow, then fog (S9, the winner's depth), then
                    // the output quantize (S10) — BY DESIGN (the manifest's
                    // ABI note; RG3/RG3w3 pin the math against an independent
                    // f64 reference: direct band comparisons, exact curve
                    // eval, the exact blend and grid).
{light_decl}                    const rgba = tab.cold[bid].rgba;
                    const pr = @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) * (1.0 / 255.0);
                    const pg = @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) * (1.0 / 255.0);
                    const pb = @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) * (1.0 / 255.0);
                    const pa = @as(f32, @floatFromInt(rgba & 0xFF)) * (1.0 / 255.0);
                    slot.gr = {kr} * pr{agr};
                    slot.gg = {kg} * pg{agg};
                    slot.gb = {kb} * pb{agb};
                    slot.ga = {ga};
{fog_lines}{quant_lines}"#,
                light_decl = light_decl,
                kr = kern(0),
                kg = kern(1),
                kb = kern(2),
                agr = glow_add("gr_arr"),
                agg = glow_add("gg_arr"),
                agb = glow_add("gb_arr"),
                ga = ga,
                fog_lines = fog_lines,
                quant_lines = quant_lines,
            ));
        }
        s.push_str("                }");
        if style_kernel && glow {
            // the quantize ALSO applies to the pure-glow branch (it is the
            // OUTPUT node); the fog does NOT (no single depth — documented)
            let st = m.style.as_ref().expect("style_kernel implies style");
            let quant_lines = if st.quantize.is_some() {
                "                    slot.gr = @round(gr_arr[lane] * QUANT_SCALE) / QUANT_SCALE;\n                    slot.gg = @round(gg_arr[lane] * QUANT_SCALE) / QUANT_SCALE;\n                    slot.gb = @round(gb_arr[lane] * QUANT_SCALE) / QUANT_SCALE;\n".to_string()
            } else {
                String::new()
            };
            s.push_str(&format!(
r#" else {{
                    // no winner: the additive glow IS the final color (the
                    // emission leg rides ABOVE the fog — no single depth; the
                    // quantize still applies: it is the OUTPUT node)
                    slot.gr = gr_arr[lane];
                    slot.gg = gg_arr[lane];
                    slot.gb = gb_arr[lane];
                    slot.ga = ga_arr[lane];
{quant_lines}                }}
"#,
                quant_lines = quant_lines,
            ));
        } else {
            s.push('\n');
        }
    }
    if !style_kernel && glow {
        s.push_str(
r#"                slot.gr = gr_arr[lane];
                slot.gg = gg_arr[lane];
                slot.gb = gb_arr[lane];
                slot.ga = ga_arr[lane];
"#,
        );
    }
    s.push_str(
r#"            }
        }
    }
}
"#,
    );
    if !glow {
        // sphere/capsule/box-only: the core fn's NEAR/FAR lane constants are
        // unused when there is no glow pass... except the capsule/box vec
        // arms use NEAR/FAR (zSlabTraceVec/boxTraceVec carry their own) —
        // the core's own NEAR/FAR serve only the glow clamp: drop them.
        s = s.replace(
            "    const NEAR = vsplat(MOSAIC_S_NEAR);\n    const FAR = vsplat(MOSAIC_S_FAR);\n    const one = vsplat(1.0);",
            "    const one = vsplat(1.0);",
        );
    }
    if !sphere && !capsule && !boxk {
        // glow-only: NEG_INF/POS_INF feed the solid arm's miss marker and
        // best_t seed (never emitted without a surface class).
        s = s.replace(
            "    const NEG_INF = vsplat(-std.math.inf(f32));\n    const POS_INF = vsplat(std.math.inf(f32));\n    const NEAR = vsplat(MOSAIC_S_NEAR);",
            "    const NEAR = vsplat(MOSAIC_S_NEAR);",
        );
    }
    s
}
