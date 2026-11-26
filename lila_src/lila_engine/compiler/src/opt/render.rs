//! ============================================================================
//! LILA OPTIMIZER — SUBSYSTEM 12: opt::render (v77) — THE PER-GAME
//! SYNTHESIZED RENDERER
//! ============================================================================
//!
//! THE THESIS (docs/OPT_RENDER.md, the full design): a game engine ships ONE
//! renderer and bends every game to fit it. LILA inverts this — the compiler
//! reads what the game DECLARES it draws (the `render #name { ... }` block,
//! section 4) and how it wants it shaded (the `style #name { ... }` block,
//! section 3), then SYNTHESIZES the renderer as game-specific source:
//!
//!   generated_renderer.zig    the ABI-8 drop-in for runtime/src/mosaic.zig
//!                             (lila_mosaic.zig imports IT as `mosaic`; the
//!                             C/wasm skins and every host stay untouched)
//!   generated_renderer.wgsl   the GPU consumer mirror, naga-validated
//!   render_manifest.json      the host contract, machine-readable
//!
//! WHAT SYNTHESIS MAY DO — the four laws (OPT_RENDER.md section 0), every
//! rewrite partitioned into exactly one legal class:
//!   L1 same-tree substitution (k0=k1=k2: one load, identical bits)
//!   L2 dead-branch elimination (kind arms outside the manifest never exist)
//!   L3 identity-op elimination (the exact-identity rotation rows)
//!   L4 equivalence-class normalization (a sphere's quat cannot change its
//!      geometry: prep stores identity, the oracle is pinned on the
//!      NORMALIZED spec)
//! Everything STYLE (cel thresholds, LUTs, baked suns) computes different
//! bits BY DESIGN — the style plane, pinned by a second independent
//! reference with measured tolerances, never by byte-comparison.
//! The binning exemption: a conservative bin set may differ freely from the
//! generic tangent cone (it can only add visits; every added visit is
//! rejected by the exact bounding-sphere reject or contributes exactly 0 to
//! the glow sums) — pinned by the coverage battery (RG2), not bytes.
//!
//! THE GATE: runtime/src/test_render_gen.zig (RG1-RG7), driven by
//! scripts/render_gate.sh. A generated renderer that has not passed the gate
//! does not ship — the softfloat doctrine, applied to graphics.
//!
//! Everything here runs when the DEVELOPER compiles (`lilac render`); the
//! player's runtime executes the finished Zig source, zero analysis left.

use std::time::Instant;
use crate::ast::{Program, Stmt};

use crate::opt::render_emit;

// ---------------- the declaration AST (filled by parser.rs) ----------------

/// The wave-1 light vocabulary (OPT_RENDER.md section 3) + v79 wave 3's
/// multi-band generalization. `flat` emits no light shaping (inside a
/// kernel-bearing style — fog/quantize present — the solid leg shades the
/// UNLIT albedo; alone, flat emits no style kernel at all: gr..ga stay the
/// legacy glow accumulation, bit-identical to generic — RG4); `cel` emits
/// the fused kernel.
#[derive(Debug, Clone, PartialEq)]
pub enum LightKind {
    Flat,
    /// MULTI-BAND cel (v79 wave 3): 1..=MAX_CEL_BANDS ascending thresholds
    /// in (0,1), Q24.8-parsed. THE LAW (the shipped 2-band form is exactly
    /// the N=1 case): lum = 0 below t0 (or nl <= 0); lum = t_k inside band
    /// k ([t_k, t_k+1) — mid bands SNAP to their floor threshold, the
    /// classic toon step); lum = nl in the TOP band (continuous — the
    /// 2-band law's character preserved). Every band test is the squared
    /// form (nl*nl >= t_k^2) behind the SAME sign guard (nl > 0).
    Cel(Vec<f32>),
}

/// The cel band ceiling (the emitted chain is unrolled; 8 bands is every
/// look a toon ramp can express — more is noise, not shading).
/// v80: THE LIMIT now flows from the Feature Manifest —
/// spec/render_spec.toml's `[[style_node]] light` `max_bands` (the
/// Table-Driven Synthesis, docs/OPT_RENDER.md §13).
pub use crate::gen_spec_registry::MAX_CEL_BANDS;

/// v79 wave 3 — FOG: the depth blend. `fog: 0xRRGGBB <start> <end>;` —
/// the WINNER's final color (style + additive glow, the whole winner
/// branch) mixes toward the fog color by f = clamp((t - start)/(end -
/// start), 0, 1) where t is the winner's ray parameter. A SURFACE law:
/// the no-winner emission branch (pure glow) is deliberately unfogged
/// (the additive accumulation has no single depth — "lights in the
/// mist", documented in the manifest).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FogDecl {
    pub color: u32, // 0xRRGGBB
    pub start: f32, // Q24.8-parsed, >= 0
    pub end: f32,   // Q24.8-parsed, > start
}

/// v79 wave 3 — QUANTIZE: the output posterize. `quantize: <levels>;` —
/// gr/gg/gb snap to round(c * (levels-1)) / (levels-1) as the LAST step
/// of the kernel (after fog); alpha is NEVER quantized (coverage law).
/// Applies to every pixel the kernel writes (winner AND pure-glow).
pub const QUANT_MIN_LEVELS: u32 = crate::gen_spec_registry::QUANT_MIN_LEVELS;
pub const QUANT_MAX_LEVELS: u32 = crate::gen_spec_registry::QUANT_MAX_LEVELS;

/// Piecewise-linear control points: (x ascending in [0,1], 0xRRGGBB).
#[derive(Debug, Clone)]
pub struct RampCurve {
    pub stops: Vec<(f32, u32)>,
}

#[derive(Debug, Clone)]
pub struct StyleDecl {
    pub name: String,
    pub light: LightKind,
    /// the declared INTEGER direction — normalized in f64 at collect time,
    /// rounded ONCE to f32 at emission (the rounding is the manifest's)
    pub sun: (f64, f64, f64),
    pub ramp: Option<RampCurve>,
    /// v79 wave 3: the depth blend (None = no fog node)
    pub fog: Option<FogDecl>,
    /// v79 wave 3: the output posterize levels (None = no quantize node)
    pub quantize: Option<u32>,
    pub line: u32,
}

/// The prim vocabulary — GENERATED since v80: the single definition lives
/// in spec/render_spec.toml (`[[primitive]]` blocks), stamped into
/// crate::gen_spec_registry by compiler/build.rs and re-exported here so
/// the checker / codegen / libyte / emitter surface is unchanged. Adding a
/// primitive is now ONE spec block + the handwritten mosaic.zig solver the
/// block points at (docs/OPT_RENDER.md §13, the Table-Driven Synthesis).
pub use crate::gen_spec_registry::PrimKind;

#[derive(Debug, Clone)]
pub struct PrimSlot {
    pub kind: PrimKind,
    pub name: String,
    /// advisory (the audit trail); the PLANE is sized by max_prims
    pub capacity: u32,
}

#[derive(Debug, Clone)]
pub struct RenderDecl {
    pub name: String,
    pub prims: Vec<PrimSlot>,
    pub style: Option<String>,
    pub max_prims: Option<u32>,
    pub tile: Option<u32>,
    pub line: u32,
}

/// Bumped whenever emission output changes shape — part of the cache key, so
/// a new emitter never silently reuses a stale artifact. v79: the wave-3
/// style nodes (multi-band cel / fog / quantize) + the drawq token wire.
/// v80: the Table-Driven Synthesis — the prim vocabulary, style limits and
/// manifest routing columns now flow from spec/render_spec.toml via the
/// generated registry (§13).
pub const EMITTER_VERSION: &str = "v80";

/// The lila.h ABI ceiling for the plane (LILA_MOSAIC_MAX_PRIMS).
pub const ABI_MAX_PRIMS: u32 = 2048;

// ---------------- the synthesized style (what the emitter bakes) ----------------

/// The ramp curve baked into three per-channel LUTs. Entries are EXACT
/// (v/255.0) f32 floats — the glow-arm quantization form, deterministic on
/// every platform. Table size from the slope bound (OPT_RENDER.md section 3):
/// n >= 1 + max|slope| * 256 (so the lerp between samples costs < 1/2 LSB of
/// the 8-bit output), clamped [64, 1024].
#[derive(Debug, Clone)]
pub struct LutIr {
    pub n: usize,
    pub r: Vec<f32>,
    pub g: Vec<f32>,
    pub b: Vec<f32>,
}

/// v79 wave 3 — the baked fog (the S7 pattern: constants synthesized in
/// f64, rounded ONCE to f32; the rounding is part of the contract).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FogIr {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub start: f32,
    pub end: f32,
    /// 1/(end - start), f64-computed, rounded once — the kernel's blend
    /// scale (the gate cross-pins it against end - start)
    pub inv: f32,
}

#[derive(Debug, Clone)]
pub struct StyleIr {
    pub name: String,
    pub light: LightKind,
    /// the f64-normalized, once-rounded sun direction (S7)
    pub sun: [f32; 3],
    /// the FIRST cel threshold (the manifest's legacy "tau" field; the
    /// full band list lives in `light`)
    pub tau: f32,
    pub ramp: Option<LutIr>,
    /// v79 wave 3: the depth blend
    pub fog: Option<FogIr>,
    /// v79 wave 3: the output posterize levels
    pub quantize: Option<u32>,
}

impl StyleIr {
    /// true when the fused style kernel is emitted: any cel band OR fog OR
    /// quantize (flat alone stays kernelless — the RG4 legacy posture).
    pub fn emits_kernel(&self) -> bool {
        matches!(self.light, LightKind::Cel(_)) || self.fog.is_some() || self.quantize.is_some()
    }
}

// ---------------- the manifest ----------------

/// What the program ACTUALLY draws — the derived-fallback audit (the "Both"
/// posture: carts with no authored style still get their inventory reported;
/// it is the trail for what a future authored style would have to cover).
#[derive(Debug, Clone, Default)]
pub struct Inventory {
    pub sprite_draws: usize,
    pub text_draws: usize,
    pub num_draws: usize,
    pub draw3d: usize,
    pub fill_tokens: usize,
    pub grad_tokens: usize,
    pub add_tokens: usize,
    pub pat_tokens: usize,
    pub sdfs: usize,
    pub fns: usize,
    pub drawq: usize,
}

pub struct RenderManifest {
    pub cart: String,
    pub render_name: String,
    /// declared classes, in declaration order (deduped; parser enforces one
    /// slot per kind)
    pub kinds: Vec<PrimKind>,
    pub slots: Vec<PrimSlot>,
    /// the module's plane cap (MOSAIC_MAX_PRIMS in the emitted module; the
    /// bridge statics shrink to it — lila.h's 2048 stays the ABI ceiling)
    pub max_prims: u32,
    pub tile: u32,
    /// None = no style ref (or light: flat) — no style kernel, gr..ga stay
    /// the legacy glow accumulation, bit-identical (RG4)
    pub style: Option<StyleIr>,
    pub inventory: Inventory,
    /// FNV-1a over the canonical form + EMITTER_VERSION — the cache key
    pub hash: u64,
}

impl RenderManifest {
    pub fn has(&self, k: PrimKind) -> bool {
        self.kinds.contains(&k)
    }

    pub fn hash_hex(&self) -> String {
        format!("{:016x}", self.hash)
    }
}

// ---------------- hashing ----------------

pub fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn f32_bits(x: f32) -> String {
    format!("{:#010x}", x.to_bits())
}

/// The canonical manifest form — everything that changes the emitted bytes,
/// nothing that doesn't (gameplay code, levels, AI, entity counts never
/// touch the key; that is the whole point of the cache).
fn canonical_key(m: &RenderManifest) -> String {
    let mut s = String::new();
    s.push_str(EMITTER_VERSION);
    s.push('|');
    s.push_str(&format!("render={}", m.render_name));
    s.push_str(&format!("|kinds={}", m.kinds.iter().map(|k| k.name()).collect::<Vec<_>>().join(",")));
    s.push_str(&format!("|max={}", m.max_prims));
    s.push_str(&format!("|tile={}", m.tile));
    match &m.style {
        None => s.push_str("|style=none"),
        Some(st) => {
            s.push_str(&format!("|style={}:{}", st.name, match &st.light {
                LightKind::Flat => "flat".to_string(),
                LightKind::Cel(ts) => format!(
                    "cel:{}",
                    ts.iter().map(|t| f32_bits(*t)).collect::<Vec<_>>().join(",")
                ),
            }));
            s.push_str(&format!(
                "|sun={},{},{}",
                f32_bits(st.sun[0]),
                f32_bits(st.sun[1]),
                f32_bits(st.sun[2])
            ));
            match &st.fog {
                None => s.push_str("|fog=none"),
                Some(f) => s.push_str(&format!(
                    "|fog={},{},{},{},{},{}",
                    f32_bits(f.r),
                    f32_bits(f.g),
                    f32_bits(f.b),
                    f32_bits(f.start),
                    f32_bits(f.end),
                    f32_bits(f.inv)
                )),
            }
            match st.quantize {
                None => s.push_str("|quant=none"),
                Some(q) => s.push_str(&format!("|quant={}", q)),
            }
            match &st.ramp {
                None => s.push_str("|ramp=none"),
                Some(lut) => {
                    s.push_str(&format!("|lut={}", lut.n));
                    // the LUT is derived from the stops; pin the source (the
                    // entries follow deterministically, but pin anyway — the
                    // key must be a function of the DECLARATION)
                    for (st_name, st_lut) in [("r", &lut.r), ("g", &lut.g), ("b", &lut.b)] {
                        s.push_str(&format!("|{}=", st_name));
                        for v in st_lut.iter() {
                            s.push_str(&f32_bits(*v));
                        }
                    }
                }
            }
        }
    }
    s
}

// ---------------- the derived inventory (the audit) ----------------

fn walk_stmts(stmts: &[Stmt], inv: &mut Inventory) {
    for s in stmts {
        walk_stmt(s, inv);
    }
}

fn walk_stmt(s: &Stmt, inv: &mut Inventory) {
    match s {
        Stmt::At { inner, .. } => walk_stmt(inner, inv),
        Stmt::If(_, a, b) => {
            walk_stmts(a, inv);
            walk_stmts(b, inv);
        }
        Stmt::While(_, body) | Stmt::For(_, _, body) | Stmt::ForNum(_, _, _, body) => {
            walk_stmts(body, inv);
        }
        Stmt::Switch(_, arms, default) => {
            for (_, body) in arms {
                walk_stmts(body, inv);
            }
            if let Some(d) = default {
                walk_stmts(d, inv);
            }
        }
        Stmt::TryCatch { body, catch_body, .. } => {
            walk_stmts(body, inv);
            walk_stmts(catch_body, inv);
        }
        Stmt::Draw(..) => inv.sprite_draws += 1,
        Stmt::DrawText(..) => inv.text_draws += 1,
        Stmt::DrawNum(..) | Stmt::DrawNumZ(..) => inv.num_draws += 1,
        Stmt::Draw3d { .. } | Stmt::Draw3DI { .. } | Stmt::Draw3DIT { .. } => inv.draw3d += 1,
        Stmt::DrawQ { .. } => inv.drawq += 1,
        _ => {}
    }
}

pub fn inventory(prog: &Program) -> Inventory {
    let mut inv = Inventory {
        sdfs: prog.sdfs.len(),
        fns: prog.fns.len(),
        ..Inventory::default()
    };
    for f in &prog.fns {
        walk_stmts(&f.body, &mut inv);
    }
    // sprite poly tokens (the 2D shading vocabulary the style would cover:
    // flat base / grad overlay / additive / noise pattern — PolyDecl's shape)
    for sp in &prog.sprites {
        for poly in &sp.polys {
            inv.fill_tokens += 1;
            if poly.grad.is_some() {
                inv.grad_tokens += 1;
            }
            if poly.add {
                inv.add_tokens += 1;
            }
            if matches!(poly.pat, crate::ast::Pat::Noise) {
                inv.pat_tokens += 1;
            }
        }
    }
    inv
}

// ---------------- LUT synthesis (S8) ----------------

pub fn synthesize_lut(curve: &RampCurve) -> LutIr {
    let stops = &curve.stops;
    // the slope bound: max |dv/dx| per channel (v in 8-bit units, x in [0,1])
    let mut max_slope: f64 = 1.0;
    for w in stops.windows(2) {
        let (x0, c0) = (w[0].0 as f64, w[0].1);
        let (x1, c1) = (w[1].0 as f64, w[1].1);
        let dx = x1 - x0;
        if dx <= 0.0 {
            continue;
        }
        for shift in [16u32, 8, 0] {
            let v0 = ((c0 >> shift) & 0xFF) as f64;
            let v1 = ((c1 >> shift) & 0xFF) as f64;
            max_slope = max_slope.max(((v1 - v0) / dx).abs());
        }
    }
    let n = ((1.0 + max_slope * 256.0).ceil() as usize).clamp(64, 1024);
    // the glow-arm quantization form: round to the 8-bit grid, then the
    // exact (v/255.0) f32 — deterministic everywhere
    const RCP_255: f32 = 1.0 / 255.0;
    let sample = |x: f64, shift: u32| -> f32 {
        let v = if x <= stops[0].0 as f64 {
            ((stops[0].1 >> shift) & 0xFF) as f64
        } else if x >= stops[stops.len() - 1].0 as f64 {
            ((stops[stops.len() - 1].1 >> shift) & 0xFF) as f64
        } else {
            let mut seg = 0usize;
            while seg + 2 < stops.len() && x > stops[seg + 1].0 as f64 {
                seg += 1;
            }
            let (x0, c0) = (stops[seg].0 as f64, stops[seg].1);
            let (x1, c1) = (stops[seg + 1].0 as f64, stops[seg + 1].1);
            let t = (x - x0) / (x1 - x0);
            let v0 = ((c0 >> shift) & 0xFF) as f64;
            let v1 = ((c1 >> shift) & 0xFF) as f64;
            v0 + t * (v1 - v0)
        };
        // round to the 8-bit grid (the entry quantization; the lerp between
        // entries adds < 1/2 LSB — the sizing rule)
        let q = (v + 0.5).floor().clamp(0.0, 255.0);
        (q as f32) * RCP_255
    };
    let mut r = Vec::with_capacity(n);
    let mut g = Vec::with_capacity(n);
    let mut b = Vec::with_capacity(n);
    for i in 0..n {
        let x = if n == 1 { 0.0 } else { i as f64 / (n - 1) as f64 };
        r.push(sample(x, 16));
        g.push(sample(x, 8));
        b.push(sample(x, 0));
    }
    LutIr { n, r, g, b }
}

// ---------------- stage 1: whole-program collection ----------------

pub fn collect(prog: &Program, cart: &str) -> Result<RenderManifest, String> {
    if prog.renders.len() > 1 {
        let names: Vec<String> = prog.renders.iter().map(|r| format!("#{}", r.name)).collect();
        return Err(format!(
            "one render block per cart (found {}: {}) — the analytic plane is singular",
            prog.renders.len(),
            names.join(", ")
        ));
    }
    let rd = &prog.renders[0];

    // style resolution (forward refs are legal — resolve after parse)
    let mut style: Option<StyleIr> = None;
    if let Some(sname) = &rd.style {
        let matches: Vec<&StyleDecl> = prog.styles.iter().filter(|s| &s.name == sname).collect();
        let sd = match matches.len() {
            0 => {
                return Err(format!(
                    "render #{}: style #{} is not declared (add a `style #{} {{ ... }}` block)",
                    rd.name, sname, sname
                ))
            }
            1 => matches[0],
            _ => {
                return Err(format!(
                    "style #{} declared {} times (line {} first) — style names are cart-global",
                    sname,
                    matches.len(),
                    matches[0].line
                ))
            }
        };
        // S7: the baked sun — normalize in f64, round ONCE to f32 (written
        // into the manifest; the rounding is part of the contract)
        let (sx, sy, sz) = sd.sun;
        let len = (sx * sx + sy * sy + sz * sz).sqrt();
        let sun = [(sx / len) as f32, (sy / len) as f32, (sz / len) as f32];
        // tau = the FIRST cel threshold (the legacy manifest field; the
        // whole band list rides `light`)
        let tau = match &sd.light {
            LightKind::Cel(ts) => *ts.first().unwrap_or(&0.0),
            LightKind::Flat => 0.0,
        };
        let ramp = sd.ramp.as_ref().map(synthesize_lut);
        // v79 wave 3 — the fog IR: color /255 per channel (the kernel's
        // exact rgba-decode form), the blend scale 1/(end-start) computed
        // in f64 and rounded ONCE (the S7 law)
        let fog = sd.fog.map(|f| {
            let inv = 1.0 / ((f.end - f.start) as f64);
            FogIr {
                r: ((f.color >> 16) & 0xFF) as f32 * (1.0 / 255.0),
                g: ((f.color >> 8) & 0xFF) as f32 * (1.0 / 255.0),
                b: (f.color & 0xFF) as f32 * (1.0 / 255.0),
                start: f.start,
                end: f.end,
                inv: inv as f32,
            }
        });
        style = Some(StyleIr {
            name: sd.name.clone(),
            light: sd.light.clone(),
            sun,
            tau,
            ramp,
            fog,
            quantize: sd.quantize,
        });
    }

    // the plane: declared max_prims (<= the ABI ceiling), else the slot sum
    let sum: u64 = rd.prims.iter().map(|p| p.capacity as u64).sum();
    let max_prims = match rd.max_prims {
        Some(v) => {
            if v > ABI_MAX_PRIMS {
                return Err(format!(
                    "render #{}: max_prims {} exceeds the ABI ceiling {} (lila.h LILA_MOSAIC_MAX_PRIMS)",
                    rd.name, v, ABI_MAX_PRIMS
                ));
            }
            v
        }
        None => {
            if sum > ABI_MAX_PRIMS as u64 {
                return Err(format!(
                    "render #{}: the slot capacities sum to {} (the ABI ceiling is {}) — declare max_prims",
                    rd.name, sum, ABI_MAX_PRIMS
                ));
            }
            (sum.max(1) as u32).min(ABI_MAX_PRIMS)
        }
    };

    let mut kinds: Vec<PrimKind> = Vec::new();
    for p in &rd.prims {
        if !kinds.contains(&p.kind) {
            kinds.push(p.kind);
        }
    }
    if kinds.is_empty() {
        return Err(format!("render #{}: no prim kinds", rd.name));
    }
    // a cel style needs a SURFACE to shade — a glow-only manifest with a
    // style is a contract violation, refused loudly
    if let Some(st) = &style {
        if st.emits_kernel()
            && !kinds.contains(&PrimKind::Sphere)
            && !kinds.contains(&PrimKind::Capsule)
            && !kinds.contains(&PrimKind::Box)
        {
            return Err(format!(
                "render #{}: style #{} needs a surface class — add `prim sphere ...` (glow rows have no normals to shade)",
                rd.name, st.name
            ));
        }
    }

    let tile = rd.tile.unwrap_or(32);
    let inventory = inventory(prog);
    let mut m = RenderManifest {
        cart: cart.to_string(),
        render_name: rd.name.clone(),
        kinds,
        slots: rd.prims.clone(),
        max_prims,
        tile,
        style,
        inventory,
        hash: 0,
    };
    m.hash = fnv1a64(canonical_key(&m).as_bytes());
    Ok(m)
}

// ---------------- stage 3/4: emission + the content-addressed cache ----------------

pub struct EmitResult {
    pub zig: String,
    pub wgsl: String,
    pub json: String,
}

/// Emit all three artifacts. Validation happens in render_verb (which can
/// keep the rejected shader next to the output for debugging).
pub fn emit_all(m: &RenderManifest) -> EmitResult {
    EmitResult {
        zig: render_emit::emit_zig(m),
        wgsl: render_emit::emit_wgsl(m),
        json: render_emit::emit_manifest_json(m),
    }
}

fn write_atomic(path: &str, bytes: &[u8]) -> Result<(), String> {
    if let Some(dir) = std::path::Path::new(path).parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("cannot create '{}': {}", dir.display(), e))?;
    }
    std::fs::write(path, bytes).map_err(|e| format!("cannot write '{}': {}", path, e))
}

/// The `lilac render` verb body. Returns Ok(true) when artifacts were
/// emitted (a render block was present), Ok(false) when the run was the
/// derived-fallback audit only (nothing emitted — no existing cart's bytes
/// change).
pub fn render_verb(prog: &Program, cart: &str, out_dir: &str) -> Result<bool, String> {
    let inv = inventory(prog);
    if prog.renders.is_empty() {
        println!("{}: no render block — the derived audit (nothing synthesized; no bytes change):", cart);
        println!(
            "  draws: {} sprite, {} text, {} num, {} draw3d, {} drawq; sprite tokens: {} fill, {} grad, {} add, {} pat; sdf blocks: {}",
            inv.sprite_draws, inv.text_draws, inv.num_draws, inv.draw3d, inv.drawq,
            inv.fill_tokens, inv.grad_tokens, inv.add_tokens, inv.pat_tokens, inv.sdfs
        );
        println!("  an authored `render #name {{ prim sphere ... ; style: #s; }}` block is what opts in (docs/OPT_RENDER.md section 4)");
        return Ok(false);
    }

    let t0 = Instant::now();
    let m = collect(prog, cart)?;
    std::fs::create_dir_all(out_dir).map_err(|e| format!("cannot create '{}': {}", out_dir, e))?;
    let cache_dir = format!("{}/.render_cache/{}", out_dir, m.hash_hex());
    let zig_path = format!("{}/generated_renderer.zig", out_dir);
    let wgsl_path = format!("{}/generated_renderer.wgsl", out_dir);
    let json_path = format!("{}/render_manifest.json", out_dir);

    // stage 4: the content-addressed cache. The key covers the render+style
    // blocks and the emitter version — editing gameplay code never touches
    // it, so the <50 ms loop is a hash + file copy (measured, printed).
    let cached = [
        format!("{}/generated_renderer.zig", cache_dir),
        format!("{}/generated_renderer.wgsl", cache_dir),
        format!("{}/render_manifest.json", cache_dir),
    ];
    let hit = cached.iter().all(|p| std::path::Path::new(p).exists());
    if hit {
        let t1 = Instant::now();
        for (src, dst) in cached.iter().zip([&zig_path, &wgsl_path, &json_path]) {
            if let Ok(bytes) = std::fs::read(src) {
                write_atomic(dst, &bytes)?;
            } else {
                return Err(format!("cache read failed: {}", src));
            }
        }
        let ms = t1.elapsed().as_secs_f64() * 1000.0;
        print_report(&m, true, ms, t0);
        v2_verb(prog, &m, cart, out_dir)?;
        return Ok(true);
    }

    let emitted = emit_all(&m);
    // a broken shader is a BROKEN BUILD (the `lilac shader` doctrine) — but
    // the rejected artifact stays next to the output so the dev can see it
    if let Err(e) = crate::opt::wgsl::validate_wgsl(&emitted.wgsl, "generated_renderer") {
        let _ = write_atomic(&format!("{}/generated_renderer.rejected.wgsl", out_dir), emitted.wgsl.as_bytes());
        return Err(e);
    }
    let ms = emitted_ms(t0);
    write_atomic(&zig_path, emitted.zig.as_bytes())?;
    write_atomic(&wgsl_path, emitted.wgsl.as_bytes())?;
    write_atomic(&json_path, emitted.json.as_bytes())?;
    // populate the cache (best-effort: a read-only out dir still emits)
    let _ = write_atomic(&cached[0], emitted.zig.as_bytes());
    let _ = write_atomic(&cached[1], emitted.wgsl.as_bytes());
    let _ = write_atomic(&cached[2], emitted.json.as_bytes());
    print_report(&m, false, ms, t0);
    v2_verb(prog, &m, cart, out_dir)?;
    Ok(true)
}

/// v83 OPT_RENDER v2 — the World & Visual Semantics synthesis (Stage 1-3:
/// analyze -> synthesize -> emit). Presence of a `world { ... }` block
/// opts the cart in; the artifacts ride the v1 output dir with their OWN
/// content-addressed cache — keyed by the STRUCTURAL hash (the six
/// invariants), so gameplay/level edits reuse the cached plan in the
/// <50 ms loop while structural edits re-derive.
fn v2_verb(prog: &Program, m: &RenderManifest, cart: &str, out_dir: &str) -> Result<(), String> {
    if prog.world.is_none() {
        return Ok(()); // not a v2 cart — the v1 path is the whole story
    }
    let t0 = Instant::now();
    let a = crate::opt::render_analyze::analyze(prog, cart)?;
    let plan = crate::opt::render_synth::synthesize(a, m.max_prims, m.tile)?;

    // the STRUCTURAL cache: the key covers ONLY the six invariants (never
    // the cart's bytes — the cache-hit proof the gate pins)
    let v2_cache = format!("{}/.render_cache_v2/{}", out_dir, plan.analysis.hash_hex());
    let artifacts: Vec<(String, String)> = {
        let mut v: Vec<(String, String)> = vec![
            ("gen_render_plan.zig".into(), format!("{}/gen_render_plan.zig", out_dir)),
            ("lila_gpu_abi.h".into(), format!("{}/lila_gpu_abi.h", out_dir)),
            ("render_plan.json".into(), format!("{}/render_plan.json", out_dir)),
        ];
        for p in &plan.passes {
            let stem = p.name();
            v.push((format!("gen_pass_{}.wgsl", stem), format!("{}/gen_pass_{}.wgsl", out_dir, stem)));
        }
        v
    };
    let hit = artifacts
        .iter()
        .all(|(name, _)| std::path::Path::new(&format!("{}/{}", v2_cache, name)).exists());
    if hit {
        // the <50 ms loop: hash + copy (measured, printed)
        let t1 = Instant::now();
        for (name, dst) in &artifacts {
            let bytes = std::fs::read(format!("{}/{}", v2_cache, name))
                .map_err(|e| format!("v2 cache read failed: {}", e))?;
            write_atomic(dst, &bytes)?;
        }
        let ms = t1.elapsed().as_secs_f64() * 1000.0;
        v2_report(&plan, true, ms, t0);
        return Ok(());
    }

    let emitted = crate::opt::render_emit_v2::emit_v2(&plan, m);
    // a broken kernel is a BROKEN BUILD (the `lilac shader` doctrine)
    for (name, src) in &emitted.passes {
        if name != "analytic" { // the analytic stub carries no entry point
            crate::opt::wgsl::validate_wgsl(src, name)?;
        }
    }
    let ms = emitted_ms(t0);
    write_atomic(&artifacts[0].1, emitted.plan_zig.as_bytes())?;
    for (name, src) in &emitted.passes {
        let file = format!("gen_pass_{}.wgsl", name);
        let dst = artifacts.iter().find(|(n, _)| *n == file).expect("artifact list covers passes");
        write_atomic(&dst.1, src.as_bytes())?;
    }
    write_atomic(&format!("{}/lila_gpu_abi.h", out_dir), emitted.gpu_abi_h.as_bytes())?;
    write_atomic(&format!("{}/render_plan.json", out_dir), emitted.plan_json.as_bytes())?;
    // populate the structural cache (best-effort: read-only out dirs still emit)
    for (name, dst) in &artifacts {
        if let Ok(bytes) = std::fs::read(dst) {
            let _ = std::fs::create_dir_all(&v2_cache);
            let _ = write_atomic(&format!("{}/{}", v2_cache, name), &bytes);
        }
    }
    v2_report(&plan, false, ms, t0);
    Ok(())
}

fn v2_report(plan: &crate::opt::render_synth::RenderPlan, hit: bool, ms: f64, t0: Instant) {
    let a = &plan.analysis;
    println!(
        "{}: opt::render v2 synthesis -> structural hash {} [{} + {} + {}]",
        a.cart,
        a.hash_hex(),
        topo_word_v2(a),
        dof_word_v2(a),
        depth_word_v2(a)
    );
    for line in &plan.report {
        println!("  {}", line);
    }
    println!(
        "  v2 artifacts: gen_render_plan.zig + {} pass kernel(s) + lila_gpu_abi.h + render_plan.json | cache: {} ({:.2} ms{})",
        plan.passes.len(),
        if hit { "HIT (structural — gameplay edits reuse)" } else { "MISS (emitted + cached)" },
        ms,
        {
            let total = t0.elapsed().as_secs_f64() * 1000.0;
            if hit { format!("; total {:.2} ms — the <50 ms loop", total) } else { format!("; total {:.2} ms", total) }
        }
    );
}

fn topo_word_v2(a: &crate::opt::render_analyze::WorldAnalysis) -> &'static str {
    use crate::ast::SpaceKind::*;
    match a.topology {
        Plane2d => "2D_plane",
        Iso25d => "2.5D_isometric",
        Heightmap => "heightmap",
        VoxelGrid => "voxel_grid",
        Free3d => "free_3D",
    }
}

fn dof_word_v2(a: &crate::opt::render_analyze::WorldAnalysis) -> &'static str {
    use crate::ast::CameraDof::*;
    match a.camera {
        Locked => "locked",
        TranslateOnly => "translate_only",
        FixedAngle(_) => "fixed_angle",
        Free6dof => "free_6dof",
    }
}

fn depth_word_v2(a: &crate::opt::render_analyze::WorldAnalysis) -> &'static str {
    match a.depth_order {
        crate::opt::render_analyze::DepthOrder::PainterStrict => "painter_strict",
        crate::opt::render_analyze::DepthOrder::MonotonicAxis => "monotonic_axis",
        crate::opt::render_analyze::DepthOrder::Arbitrary3d => "arbitrary_3d",
    }
}

fn emitted_ms(t0: Instant) -> f64 {
    t0.elapsed().as_secs_f64() * 1000.0
}

fn print_report(m: &RenderManifest, hit: bool, ms: f64, t0: Instant) {
    let kinds: Vec<&str> = m.kinds.iter().map(|k| k.name()).collect();
    println!("{}: opt::render {} synthesis -> manifest {} [{}]", m.cart, EMITTER_VERSION, m.hash_hex(), {
        let dirs: Vec<String> = m.slots.iter().map(|s| format!("{} {} ({})", s.kind.name(), s.name, s.capacity)).collect();
        dirs.join(", ")
    });
    println!("  render #{}: kinds {} ({}), plane {} prims{}",
        m.render_name,
        kinds.join("+"),
        m.tile,
        m.max_prims,
        if m.max_prims < ABI_MAX_PRIMS {
            format!(" (bridge statics shrink {} -> {})", ABI_MAX_PRIMS, m.max_prims)
        } else {
            String::new()
        }
    );
    match &m.style {
        None => println!("  style: none — gr..ga stay the legacy glow accumulation (bit-identical, RG4)"),
        Some(st) => {
            match &st.light {
                LightKind::Flat => println!(
                    "  style #{}: flat — {}",
                    st.name,
                    if st.fog.is_some() || st.quantize.is_some() {
                        "the unlit albedo under the wave-3 nodes".to_string()
                    } else {
                        "no style kernel emitted (the fallback contract)".to_string()
                    }
                ),
                LightKind::Cel(ts) => println!(
                    "  style #{}: cel {} ({}), sun baked ({:.7}, {:.7}, {:.7} — f64-normalized, one round), ramp {}",
                    st.name,
                    if ts.len() == 1 { "2-band".to_string() } else { format!("{}-band", ts.len() + 1) },
                    ts.iter().map(|t| format!("{}", t)).collect::<Vec<_>>().join(" "),
                    st.sun[0], st.sun[1], st.sun[2],
                    match &st.ramp {
                        Some(lut) => format!("-> {}-entry LUT (slope-sized, exact v/255 entries)", lut.n),
                        None => "none (linear lum)".to_string(),
                    }
                ),
            }
            if let Some(f) = &st.fog {
                println!(
                    "  fog: 0x{:06X} [{} .. {}] (the surface blend; f64 inv rounded once: {})",
                    (f.r * 255.0 + 0.5) as u32 * 0x10000 + (f.g * 255.0 + 0.5) as u32 * 0x100 + (f.b * 255.0 + 0.5) as u32,
                    f.start, f.end, f.inv
                );
            }
            if let Some(q) = st.quantize {
                println!("  quantize: {} levels (the output posterize, gr..gb only — alpha never)", q);
            }
        }
    }
    println!("  derived audit: {} sprite, {} text, {} num, {} draw3d, {} drawq draws; tokens {}/{}/{}/{} (fill/grad/add/pat); {} sdf blocks",
        m.inventory.sprite_draws, m.inventory.text_draws, m.inventory.num_draws, m.inventory.draw3d, m.inventory.drawq,
        m.inventory.fill_tokens, m.inventory.grad_tokens, m.inventory.add_tokens, m.inventory.pat_tokens,
        m.inventory.sdfs);
    println!("  emitted: generated_renderer.zig (ABI-8 drop-in) + generated_renderer.wgsl (naga-validated) + render_manifest.json");
    println!("  specializations: S1 k-collapse  S2 rotation-normalization  S4 exact-conic-bound (camera-relative, zero transcendentals in binning)  S5 kind-narrowing  S6 cel-squared  S7 baked-sun  S8 ramp-LUT");
    println!("  cache: {} ({:.2} ms {}; total {:.2} ms)",
        if hit { "HIT — files reused" } else { "MISS — emitted + cached" },
        ms,
        if hit { "hash + copy" } else { "emission + naga" },
        t0.elapsed().as_secs_f64() * 1000.0);
    println!("  gate: scripts/render_gate.sh must pass before this ships (docs/OPT_RENDER.md section 10)");
}

// probe
