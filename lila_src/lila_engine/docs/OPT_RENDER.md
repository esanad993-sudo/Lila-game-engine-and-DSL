# OPT_RENDER — the per-game synthesized renderer (v77)

**Thesis.** A game engine ships ONE renderer and bends every game to fit it.
LILA inverts this: the compiler reads what the game actually draws — its
primitive classes, its transform contracts, its shading style — and
**synthesizes the renderer as game-specific source** (`generated_renderer.zig`
+ `generated_renderer.wgsl`), specialized until nothing generic remains.
The generic analytic module (QUILL v70–71, renamed MOSAIC analytic v72,
`runtime/src/mosaic.zig`) is **retired from the shipping path** and kept as
the differential ORACLE — the softfloat pattern applied to graphics.

This document is the corrected, buildable version of the original design
sketch. Where the sketch and the codebase's laws disagreed, the laws won;
every disagreement is named in §1.

---

## 0. The four laws (what synthesis may and may not do)

The original sketch proposed "algebraic rewrite rules" and "custom symbolic
polynomials" as if any math that computes the same REAL number were
acceptable. The engine's doctrine is stricter — every reform is pinned
byte-identical against an oracle — so `opt::render` partitions every rewrite
into one of exactly four LEGAL classes. Anything else is either illegal or
lives on the style plane under a measured tolerance:

**L1 — Same-tree substitution.** Replace a runtime load with a comptime
constant ONLY when the bits are provably equal, leaving the expression tree
verbatim. Legal because the same ops in the same order on the same inputs
produce the same bits on every IEEE target. Example: a sphere archetype's
`k0 = k1 = k2` (buildTable computes `1.0/(a*a)` three times — identical bits),
so the specialized arm reads one `k` and feeds it into the generic tree
`k*dx*dx + k*dy*dy + k*dz*dz` — same association, same bits.
ILLEGAL under L1: factoring `k*(dx*dx+dy*dy+dz*dz)`, re-association,
distribution, fusing multiplies — real-number-equal but not bit-equal.

**L2 — Dead-branch elimination.** Remove a branch the type system (or the
archetype contract) proves unreachable. The generic `quadInside` carries the
A<0 two-nappes law; an ellipsoid's `A = k0dx²+k1dy²+k2dz² > 0` always (the
code's own comment says so, mosaic.zig:858). The sphere arm drops the branch.
The ±INF slab clip for self-bounded kinds is the same class: `@max(t, -inf)`
and `@min(t, +inf)` are exact identities, so removing them is bit-invisible.

**L3 — Identity-op elimination.** The v71 `ident` fast path proves the
rotation rows are EXACTLY identity by float equality; when the archetype
contract makes that a compile-time fact, the rotation multiply is deleted
(multiplication by exactly 1.0 and addition of exactly 0.0·x is IEEE-exact,
so the generic ident path and the deleted path agree bit-for-bit).

**L4 — Equivalence-class normalization.** Some runtime parameters are
mathematically irrelevant to a declared archetype; the generated renderer
defines them away and the oracle is pinned on the NORMALIZED spec. A sphere's
quaternion cannot change its geometry (a==b==c ⇒ rotation-invariant trace),
so the sphere archetype IGNORES the orientation: prep stores `l = oc` (world
frame), the kernel never rotates, and the gate proves equality against
generic-mosaic-fed-the-same-spec-with-identity-quat. This is a stronger move
than "enforce identity loudly" (the original sketch's option): hosts keep
feeding shared transform buffers, and the equivalence is proven, not demanded.

Everything the game's STYLE asks for — squared N·L thresholds, LUT-mapped
curves, baked sun constants — computes DIFFERENT bits by design. That is the
style plane: geometry (t, id, zq, normal) stays byte-identical to the oracle;
style outputs are pinned by a SECOND, independent reference implementation
with measured, documented tolerances (the wgpu-leg doctrine: "coverage exact,
floats documented, never a mystery epsilon").

**The binning exemption.** Tile bins are not float outputs. The winner law
(strict `<`, first-listed wins ties) and the glow accumulation (id order) are
functions of the VISIT ORDER, and a conservative bin set can only add visits,
never remove one (any prim that hits a pixel covers that pixel's tile under
every conservative bound). Therefore a synthesized bound may differ freely
from the generic tangent cone as long as it stays conservative — pinned the
G4/G10 way (brute-force coverage battery), not by byte-comparison. This is
where the "4-instruction screen bound" lives: the generic sphere bound costs
asin + atan2 + tan per axis per frame (the module's only transcendentals);
the synthesized sphere bound is `center ± rb` projected through the
pinhole — 2 divisions, zero transcendentals, conservatively larger.

---

## 1. What the original sketch got wrong (and the fix)

The sketch was written against an idealized LILA. Six corrections, each
load-bearing:

1. **"During LILA's existing static analysis pass, the compiler collects
   which shapes exist"** — no wire exists. No VM opcode emits analytic prims;
   the v74 feed is HOST-authored C (`lila_mosaic_build`, lila.h ABI 8). The
   compiler cannot observe host-fed PrimSpecs at all.
   **Fix — Stage 0 (the wire):** the game DECLARES its render surface in the
   DSL (new `render`/`style` blocks, §3–4); the compiler synthesizes a module
   that exports the exact ABI-8 surface, so hosts swap one import and zero
   host code changes. The VM-opcode wire (game code emitting analytic prims
   directly) is designed in §8 and marked experimental.

2. **"The synthesizer collapses the 10-coefficient quadric matrix Q"** —
   there is no 10-coefficient matrix. The resident form is already minimal:
   HotRow 16 B (center + bound), ColdRow 48 B (quat + four k-coefficients +
   slab + payload), all ABI-pinned and mirrored in lila.h.
   **Fix:** the sphere collapse is `k0=k1=k2` (three loads → one, same bits,
   L1) plus rotation normalization (L4) plus the dead inside-set branches
   (L2) plus the transcendental-free bound (binning exemption). The wins are
   real but they are enumerated exactly, not hand-waved.

3. **"Replaces the projective conic solver"** — there is no conic solver in
   the pixel path; solids are closed-form quadratics (Kahan-paired solveQuad)
   and the disc arm is a plane + one quadratic test. The expensive part was
   always BINNING (the tangent cone), not the solve.
   **Fix:** see the binning exemption, §0.

4. **"Emits render_archetype_bullets(), render_archetype_terrain()… one
   tight loop per active archetype"** — free pass-splitting breaks the tie
   law. The winner is strict-`<` first-listed; the glow kernel accumulates
   in id order; a kind-major pass reorder changes who wins exact-t hits
   (adversarially constructible: two same-radius spheres symmetric about the
   camera).
   **Fix:** the visit order stays THE unified (bucket, id) plan order — the
   counting sort and CSR bins are emitted verbatim. Specialization splits
   the ARM BODIES, not the passes: a game with kinds {sphere} gets a loop
   with no kind branch at all; {sphere, glow} gets a 2-way predictable
   branch; no unreachable arms are ever emitted. (The sketch's own edge
   case #1 gestured at this; the tie law is the precise statement.)

5. **"Style-baked shading … drops sqrt normalization, compares (N·L)²
   directly"** — correct idea, wrong plane. In the geometry kernel that is
   illegal (L1–L4 all fail); in the style kernel it is the point.
   **Fix:** the emitted cel predicate is exactly
   `lit = (nl > 0.0) and (nl*nl >= TAU_SQ)` — the sign guard the sketch
   demanded (edge case #2) is load-bearing: τ > 0 makes back-facing normals
   pass the squared test ((N·L)² ≥ τ² has solutions N·L ≤ −τ), and the guard
   kills them. `TAU_SQ` is baked comptime. The band-edge disagreement vs the
   direct `nl >= τ` reference is MEASURED by the gate (zero on gate scenes
   outside a 2⁻¹² window of τ, counted inside it).

6. **"50 distinct materials → 50 mega-loops blows L1i"** — right diagnosis,
   wrong unit. The emitted loop count is bounded by KINDS (≤ 9), never by
   assets or materials; per-asset constants ride the existing per-prim rows
   (rgba/token). The I-cache trap cannot occur by construction.

---

## 2. Stage 0 — the wire (what exists, what is added)

```
game.lila                         the DSL surface (NEW, §3–4)
  render #scene { prim sphere bullets (256); prim glow sparks (64); style: #toon; }
  style  #toon  { light: cel 0.35; sun: 1 1 1; ramp: curve { ... }; }
        │
        ▼  lilac render game.lila -o out/
compiler/src/opt/render.rs        manifest → synthesis → emission → cache
        │
        ├── out/generated_renderer.zig    ABI-8 drop-in (build/prep/plan/bins/
        │                                 renderTile/trace/normal, sphere+glow
        │                                 specialized, style kernel fused)
        ├── out/generated_renderer.wgsl   the GPU consumer, specialized
        ├── out/render_manifest.json      the content-addressed cache key
        └── report rows + timing (stdout)
        │
        ▼  scripts/render_gate.sh (the differential must pass)
runtime/src/test_render_gen.zig   THE GATE: generic mosaic.zig = ORACLE
```

The generated module is SELF-CONTAINED (never imports mosaic.zig): its own
extern rows — byte-for-byte the ABI-8 layouts (HotRow 16 / ColdRow 48 /
Prep 76 / PrimSpec 60 / Hit 40 / Stats 48, each comptime-pinned with
`@compileError` guards, cross-pinned against mosaic.zig by the gate) — its
own build/prep/plan/bins/render/trace/normal. Hosts switch by importing the
generated module where `lila_mosaic.zig` imports mosaic.zig today (one line;
the C-export skin `lila_c.zig` is untouched).

**What the generated module enforces loudly (the manifest IS the contract):**
a kind byte outside the declared set is `-3 bad-spec (kind <k> not in this
game's render manifest)`; an ellipsoid row with a≠b≠c under a sphere
archetype is `-3 bad-spec (sphere archetype requires a == b == c)`. The
classes never reach the wire: the presence of the specialized arm IS the
proof's bit (the collide_class doctrine).

---

## 3. The Style IR — `style #name { ... }`

A dev-time declaration block (the `sdf`-block pattern: parsed by the
compiler, never carried by the .libyte, invisible to the VM/checker). The
v77 vocabulary + v79's wave-3 nodes — small, closed, each feature proven
end-to-end:

```lila
style #toon {
  light: cel 0.35 0.7;  // MULTI-BAND cel (v79): 1..=8 ascending thresholds
                         // (Q24.8) — 3 bands here: 0 < 0.35; 0.35 in
                         // [0.35, 0.7); nl continuous above
  sun: 1 1 1;           // integer direction, compiler-normalized (f64) -> f32 constants
  ramp: curve { 0: 0x606060  0.55: 0xB0B0D0  1: 0xFFFFFF };  // -> LUT
  fog: 0x8090A8 4.0 16.0;   // v79: the surface depth blend (0xRRGGBB, start, end)
  quantize: 24;            // v79: the output posterize (2..=256 levels)
}
```

* `light: flat;` — no light response; alone, the style kernel is not
  emitted (the RG4 legacy posture). Under fog/quantize the kernel DOES
  emit with the UNLIT ALBEDO law (the ramp is inert under flat — the flat
  law is "the color is the prim's rgba").
* `light: cel <t> [<t> ...];` — the squared-threshold band pick (§1.5).
  v79 MULTI-BAND LAW: `lum = 0` below t0 (or nl <= 0); `lum = t_k` inside
  band k (mid bands SNAP to their floor threshold — the toon step); `lum =
  nl` in the TOP band (continuous — the 2-band law's character; the shipped
  single-tau form is EXACTLY the N=1 case, emitted byte-identically).
  Every band test is the squared form behind the SAME sign guard.
* `sun: x y z;` — three INTEGER components (the DSL's decimals are Q24.8;
  integers keep the declaration exact). The compiler normalizes in f64,
  rounds once to f32, bakes three comptime constants — the "baked fixed
  sun" from the sketch, with the rounding written down.
* `ramp: curve { ... }` — piecewise-linear control points, x ascending in
  [0,1], colors 0xRRGGBB. **LUT synthesis:** the curve is evaluated at
  build time into a table sized from its slope bound — `n ≥ 1 + max|slope|·256`
  (so linear interpolation between samples costs < ½ LSB of 8-bit output),
  clamped [64, 1024]; entries are exact `(v/255.0)` floats (the glow-arm
  quantization form, deterministic everywhere); domain clamped [0,1].
  The emitted lookup is ONE array read + one lerp — the sketch's "arbitrary
  math → single memory read", with the sizing rule the sketch asked the
  interval analyzer for (opt::ranges already proves domains; the curve's
  domain is closed [0,1] by construction, so the bound is exact).
* `fog: 0xRRGGBB <start> <end>;` (v79 wave 3) — the SURFACE depth blend:
  the WINNER's whole color (style + additive glow) mixes toward the fog
  color by `f = clamp((t - start) * inv, 0, 1)` where t is the winner's ray
  parameter. `inv = 1/(end-start)` is computed in f64 at synthesis and
  rounded once (the S7 law). The no-winner emission branch (pure glow) is
  deliberately UNFOGGED — the additive accumulation has no single depth
  ("lights in the mist", pinned by RG3w3's glow-branch checks).
* `quantize: <levels>;` (v79 wave 3, 2..=256) — the OUTPUT POSTERIZE:
  gr/gg/gb snap to `round(c·(levels−1))/(levels−1)` as the LAST kernel
  step (after fog). Alpha is NEVER quantized (coverage law). Applies to
  every pixel the kernel writes — the winner AND the pure-glow branch.

The fused style kernel (emitted once, run only on the winner):

```
nl   = nx*SUN_X + ny*SUN_Y + nz*SUN_Z        // comptime constants
lum  = band_pick(nl)                          // the (multi-band) squared chain
                                               // behind the nl > 0 sign guard
out  = rgba_rgb * ramp(lum)                   // per channel; alpha = rgba_a
gr..ga = out + glow_add                       // additive glow composites last
fog_f = clamp((t - FOG_START) * FOG_INV)      // S9: the winner's depth
gr..gb = mix(gr..gb, FOG_RGB, fog_f)          // (the emission leg rides above)
gr..gb = round(gr..gb * QUANT_SCALE) / QUANT_SCALE   // S10: the output grid
```

**ABI note (documented evolution):** without a style block the generated
module writes gr..ga as the legacy glow-only accumulation — bit-identical to
generic. With a style block active, gr..ga become the FUSED final linear-light
color (style(winner) + additive glow). The change is the point of replacing
QUILL; it is declared in the module header and render_manifest.json, and the
gate pins both behaviors.

**Derivation fallback** (for carts with no style block — the "Both" posture):
`lilac render` derives a style manifest from what the program actually does —
sprite poly tokens (`add:`, `grad:`, `pat:`), per-draw rgba arithmetic, the
runner knob set — and REPORTS it (report rows), but emits no style kernel.
No existing cart's bytes change; the derived manifest is the audit trail for
what a future authored style would have to cover.

---

## 4. The Render Manifest — `render #name { ... }`

```lila
render #scene {
  prim sphere bullets (256);   // kind archetype-name (capacity, advisory)
  prim glow   sparks (64);
  style: #toon;               // binds the style block (checked)
  max_prims: 320;             // sizes the module's plane (default: sum)
  tile: 32;                   // comptime tile edge (default 32)
}
```

One render block per cart. Unknown kinds parse-error with the legal v77 set
named (`sphere | glow` — the wave-1 vocabulary; capsule/box/cylinder are
later waves, §9). `style:` must reference a declared style block. Duplicate
prim names are errors. The block contributes ZERO bytes to the .libyte —
like `sdf`, it is a dev-time authoring surface consumed only by
`lilac render`, with one precise caveat the gate pins: block NAMES are
atoms, and the atom table serializes every interned name — so a style or
render block that introduces a FRESH `#name` adds that name's characters
to the wire (the same law as any other declaration's name). Reuse the
cart's own vocabulary and the bytes are identical; the fixture proof
compiles the cart with and without the `style:` binding and `cmp`s the
cartridges.

**Stage 1 — whole-program collection** runs over the parsed program:
the render block (kinds, capacities, style ref) + the style block (features)
+ the draw-statement inventory (2D sprite draws, draw3d*/text/num counts,
sprite style tokens) + the sdf blocks (already-consumed WGSL tracers). The
inventory is what the DERIVED fallback reports and what the report rows show
("this game: 2 sprite archetypes, additive+grad tokens; analytic plane:
sphere+glow, cel-2 style, baked sun, 3-entry ramp -> 256-entry LUT").

---

## 5. Stage 2 — math synthesis (wave 1, exactly what is proven)

| # | Specialization | Law | Effect |
|---|---|---|---|
| S1 | Sphere k-collapse: one `k = cl.k0` load feeds the verbatim generic tree | L1 | 3 loads→1; same bits |
| S2 | Sphere rotation normalization: prep writes `l = oc`, ident forced; kernel never rotates | L4 (+L3) | 9 mults + branch per visit gone; oracle pinned on identity-quat spec |
| S3 | Dead inside-set branches: no A<0 two-nappe law, no ±INF slab clip, detail always `.quadric` | L2 | ~10 ops per solve gone |
| S4 | Sphere screen bound: project center, add `rb`·focal/depth (2 divs, slack law), behind-cull, inside-sphere→whole screen | binning exemption | asin+atan2+tan per axis per frame GONE (the module's only transcendentals) |
| S5 | Kind-arm narrowing: loop body over {declared kinds} only; single-kind games branch-free | L2 | the 9-way switch and 7 dead arms never exist |
| S6 | Cel squared-threshold + sign guard (§3), TAU_SQ comptime | style plane | band pick = 2 flops + select |
| S7 | Baked sun: three f32 comptime constants (one documented f64 round) | L1 | no light dir load/multiply |
| S8 | Ramp LUT: slope-sized table, exact /255.0 entries, clamped lerp | style plane | arbitrary curve = 1 read + lerp |

The sketch's "symbolic autodiff + Horner factorization per asset" (blended
quadric/SDF assets) is wave 3 (§9): it needs a term-rewriting engine the
corpus has not yet demanded — every 3D demo today is tri-soups and
single-kind analytic scenes.

---

## 6. Stage 3 — emission

Flat single-pass string emission (no IR objects, no AST — the sketch's
"pre-allocated buffer" point, kept). The emitted `generated_renderer.zig`:

* header: manifest hash, feature list, the ABI note, the loud contracts;
* `comptime` layout pins (every extern row) + `@compileError` guards;
* `build()` — per-kind validation mirroring generic `buildTable` EXACTLY
  (same accept/reject on the same rows: a,b,c>0, zero-quat BadSpec, glow
  c>0; sphere adds a==b==c; k/rb computed by the same expressions);
* `prepFrame()` — sphere rows: L4 normalization; glow rows: verbatim;
* `planFrameInto()`/`Bins`/`tBucket()` — the counting sort + CSR verbatim;
  `binPrim()` dispatches only the declared kinds (S4 for spheres);
* `renderTileCore()` + `renderTileVecCore()` — the 8-lane kernel with only
  the declared arms (S5), fused style kernel (S6–S8) on the winner, scalar
  re-trace for detail+normal (the G7 same-tree law, kept: the generated
  module owns its own equivalence proof and keeps the strongest one);
* `traceWorld()`/`normalWorld()` — the exact gameplay probes, specialized.

`generated_renderer.wgsl` mirrors the wgpu consumer contract (CSR bins +
packed 35-u32-lane prim rows) with the same specializations — only declared
trace fns, comptime constants, the fused style kernel — and is validated by
naga IN THE COMPILER before success is reported (the `lilac shader`
doctrine: a broken shader is a broken build).

`render_manifest.json` carries: the kinds + capacities, style features,
LUT sizes, the manifest hash (§7), and the ABI notes. It is the host
contract document, machine-readable.

---

## 7. Stage 4 — the sub-50 ms loop (content-addressed cache)

The cache key is `hash(render block + style block + emitter version)` —
NOT of gameplay code. Editing enemy HP, levels, AI, entity counts never
touches the key: `lilac render` reports `cache hit — 0 ms emission, 0 ms
Zig recompile` (the emitted files are untouched; `build_game.sh --render`
compares the embedded manifest-hash header before invoking zig).
Style edits re-emit only the kernel file. Emission is measured and printed;
the synthesis itself is rule-based per-kind (microseconds — no SMT, no
e-graphs, matching the sketch's "rewrite rules, not a solver").

---

## 8. Staged-B (SHIPPED, v78 + v79): the VM-opcode wire

The arch doc called the game-code wire "future work"; it is now the
PRIMARY surface — a real game (demo/render_demo.lila) drives the analytic
plane from its own draw fns, end to end:

* Grammar: `drawq(#arch, x, y, z, r, tok, rgba);` in draw fns — one
  statement per archetype, streaming into a per-archetype ring on the VM
  side. Parser, checker (slot resolution + draw-pass placement + the loud
  no-render-block error) and codegen are all wired. v79: `tok` is the
  row's u16 PAYLOAD (Q24.8 clamped to [0, 65535] on append); per-kind
  meaning by the manifest's contract — under CAPSULE it is the
  half-length in Q8.8 (the same /256 scale as r), sphere/glow/box ignore
  it.
* Opcode: `OP_DRAWQ 0xE5` (U8, None, None), operand a = archetype slot;
  the VM appends a packed 24 B row (cx,cy,cz: f32, r: f32, rgba: u32,
  token: u16) to the analytic plane OUTSIDE c.mem (the texmap/drawlist
  doctrine — never hashed, never snapshotted, wiped on load and per
  frame). Interpreter AND BOTH AOT TIERS append through the one
  `lila_drawq` leaf (runtime/src/lila_aot_bridge.zig) — the plane is
  tier-identical by construction, and `runner --dump-drawq` PROVES it as
  a byte differential (the movie's c.mem chain cannot see the plane).
* The .libyte WIRE: the code carrying OP_DRAWQ bumps the cart to ver 18
  (v79 — the TOKEN ARITY: OP_DRAWQ pops six values) with flags bit 9 and
  a LAST trailer after the asset trailer — `[n_slots u8][per slot:
  kind u8 | cap u16]`, declaration order. The ZERO-BYTES law survives: a
  render/style block with NO drawq call compiles to its exact pre-v78
  bytes (the version gate is the CODE's property, not the declaration's).
  The loader enforces ver >= 17 <=> bit 9 in both directions (tamper
  floor), REFUSES ver 17 (the retired v78 5-pop arity — a v17 cart would
  miseexecute: silent geometry corruption; ERR_VERSION, never a
  downgrade-and-pray), and configures the rings; capacities are validated
  at compile time AND load time (max 16 slots, sum <= 2048 — the checker
  mirrors the loader's ERR_LIMIT_DRAWQ).
* The plane feeds the SAME generated module: the bridge's
  `buildFromDrawq()` stages ABI-60 specs from the rows (per-slot kind
  semantics in the manifest's contract), then `frameFromDrawq()` runs
  the pinhole + bins from the cam3 registers — zero host code.
  v79 WAVE 3 — ALL FOUR kinds ride the wire: sphere (a=b=c=r), glow
  (sigma=R=r), CAPSULE (a=b=c=r, token = the Q8.8 half-length, z0/z1 =
  -/+hl, WORLD-Z-ALIGNED — the identity quat; rotated capsules are the
  ABI-8 host path's) and BOX (a=b=c=r — the uniform cube; non-uniform
  oriented boxes stay the ABI-8 host path's). The row->spec law is
  pinned BIT-EXACTLY by the bridge-truth subtest in
  test_render_demo.zig (the ABI-8 buildTable's own expressions).
* Overflow is a LOUD named error (the plane latches the slot; the host
  surfaces it and fails the run — dropped draws are corruption, not
  degradation). The flood variant (demo/render_demo_flood.lila) is the
  negative test: it MUST latch.
* Determinism: rows append in draw order; the counting sort is
  integer-keyed — the whole-loop determinism proofs
  (scripts/render_demo_e2e.sh: reruns byte-identical, the PPM frame)
  extend the v27 drawlist law unchanged.

The ABI-8 host feed remains the other proof path (RG1-RG7); both surfaces
share one generated module.

---

## 9. Roadmap (waves, in corpus-demand order)

1. **wave 1 (v77, shipped):** sphere + glow, cel-2 + baked sun + ramp
   LUT, the four laws, the gate, the cache. Proven on fixture carts + the
   derived-fallback audit of every existing demo.
2. **wave 2 (v78, SHIPPED):** capsule + box archetypes — capsule under the
   convex-union law (both end balls' exact conic intervals, closed form),
   box via the projected-corner hull + the oriented slab solver; binning
   is now ZERO transcendentals for every kind (S4's quadratic-root form,
   §5); `render` capacities are HARD ring limits on the drawq plane.
   Multi-band cel / fog / quantize style nodes remain wave 3.
3. **wave 3 (v79, PARTIALLY SHIPPED — the two user-named items):**
   capsule/box drawq rows at the BRIDGE are IN — the token arg rides the
   wire (v18's arity), the bridge maps all four kinds, the law is
   bit-exact-pinned (§8); the style nodes are IN — MULTI-BAND CEL
   (N thresholds, the 2-band law generalized), FOG (depth blend on the
   winner's color, RRGGBB + start/end in Q24.8), and QUANTIZE (output
   posterize, gr..gb to the levels grid — alpha never) — §3's vocabulary,
   the RG3 reference battery extended to every node. STILL OPEN from the
   original wave-3 list: blended-asset symbolic synthesis (the sketch's
   autodiff + Horner) behind a real term-rewriter, legal ONLY on the
   style plane or behind a new-oracle differential; cylinder→2D under an
   `unrotated` contract; per-game tile sizing from measured prim density.
4. **wave 4:** PGO on the WGSL leg (the forge/wgslpgo mirror); the tile
   loop on the engine's futex worker pool (arch doc §12's documented open
   seam).

---

## 10. The gate (`runtime/src/test_render_gen.zig`)

The differential that must pass before any generated renderer ships
(`scripts/render_gate.sh` regenerates the fixtures, then runs it):

* **RG1 (geometry byte-identity):** randomized + adversarial scenes
  (sphere clusters, tangent rays, camera inside bounds, exact-tie pairs,
  behind-camera, near/far clips) through generic mosaic.zig (oracle, specs
  normalized per L4) and the generated module — `t`, `id`, `zq`, `nx/ny/nz`
  byte-for-byte, both scalar and 8-lane kernels.
* **RG2 (bins conservativeness):** the S4 bound vs brute-force ray
  sampling — every true hit's tile is inside the emitted range (the G4/G10
  battery, adapted).
* **RG3 (style tolerance):** the fused style output vs an INDEPENDENT
  reference in the test (direct `nl >= τ`, f64 curve eval) — max color
  error pinned (LUT: ≤ ½ LSB by sizing; measured and printed), band-edge
  disagreement events counted (must be 0 outside the 2⁻¹² τ-window).
* **RG4 (no-style fallback):** a manifest without a style block writes
  gr..ga bit-identical to generic glow accumulation.
* **RG5 (contract loudness):** foreign kind bytes, a≠b≠c sphere rows,
  zero quats → the named errors, never wrong pixels.
* **RG6 (layout cross-pins):** every emitted row's `@sizeOf` equals
  mosaic.zig's — the ABI-8 bytes cannot drift.
* **RG7 (determinism):** same inputs → same bytes, run twice.

---

## 11. STATUS (v79 — the wave-3 nodes shipped, measured on this sandbox)

**v79's additions, all green:**

* **CAPSULE/BOX DRAWQ ROWS AT THE BRIDGE (§9's wave-3 item):** the drawq
  grammar is now `drawq(#arch, x, y, z, r, tok, rgba);` — the token is the
  row's u16 payload (Q24.8 clamped; under capsule the Q8.8 HALF-LENGTH, the
  same /256 scale). The wire bumps to **libyte ver 18** (OP_DRAWQ pops six
  values); ver 17 — the retired 5-pop arity — is REFUSED loudly (a v17
  cart would miseexecute: silent geometry corruption; ERR_VERSION, and a
  forged-header test pins it). The bridge's buildFromDrawq maps ALL FOUR
  kinds (sphere / glow / capsule: a=b=c=r, z0/z1=∓hl, world-z-aligned;
  box: the uniform cube), the law pinned BIT-EXACTLY by the bridge-truth
  subtest. The demo game now streams 4 slots (96 spheres + 64 glows + 12
  capsule beams + 4 box walls = 68 rows/frame), rendered by ITS OWN
  synthesized module end to end.
* **THE WAVE-3 STYLE NODES (§3):** multi-band cel (1..=8 thresholds, the
  descending squared chain behind the sign guard, mid bands snap, the top
  band continuous — N=1 emits the v78 text byte-identically), **fog**
  (the winner's depth blend; the emission leg rides above — "lights in
  the mist"), and **quantize** (the output posterize, gr..gb only, alpha
  never). The demo game's style carries all three; the w3 fixture
  (demo/render_sphere_w3.lila + its no-style twin) pins them in the gate
  as **RG3w3** (373k winner pixels + 35k pure-glow vs an independent f64
  reference: max channel error 0.000000 outside the quantize-boundary
  window, 0 band-edge disagreements outside the 2^-12 window). The
  zero-bytes law holds (the w3 twin cmp's identical). EMITTER_VERSION is
  v79 (the cache invalidates by key, never silently reuses).

**Shipped and green (v78.2, carried):** the DSL surface (parser + AST:
`style`, `render`, `drawq`), the collector, the emitters (Zig + WGSL +
manifest.json), the naga validation, the content-addressed cache, the
`lilac render` verb, the wave-1 fixtures (demo/render_sphere.lila + the
no-style twin), the wave-2 prims cart (demo/render_prims.lila: capsule +
box), the gate (test_render_gen.zig: RG1-RG7 + RG3w3 ALL GREEN via
scripts/render_gate.sh), the A/B ledger (bench_render_ab.zig), Staged-B
END TO END (§8: demo/render_demo.lila drives the plane through OP_DRAWQ —
rings, bridge, byte determinism, the PPM frame, and the flood overflow
negative test, all via scripts/render_demo_e2e.sh), and the whole-game
integration (scripts/build_game.sh --render stages the engine with the
synthesized module AS mosaic.zig; the native binary's interp-vs-AOT movie
differential is byte-identical AND the drawq plane compares
byte-identical across tiers via `--dump-drawq`).

**The A/B ledger's honest verdict (320 prims, 320x180, best-of-40,
ReleaseFast):** the plan arm — S4's territory — runs **2.58x faster**
(24.2 -> 9.4 us; the generic's asin+atan2+tan per axis per prim are the
oracle's binning cost, and the generated bound is the closed-form
quadratic). The per-mark kernel cost is 46% cheaper (878.7 vs 1638.9
ns/mark — S1/S2/S5). The full-frame total for the no-style twin is
**1.85x** (2126 -> 1149 us; marks 1.000x — the exact conic bound covers
the oracle's silhouette with zero inflation). The STYLE variant's frame
(1.32x) produces a toon-shaded image the generic module cannot produce
at any price: the cel+ramp kernel is NEW work, not overhead.

**The v77 findings, resolved:**
1. (v77 #1, the 1.15x box-bound inflation) The corner-slope box bound is
   RETIRED: S4 now solves the projected conic EXACTLY — per axis, the two
   tangent slopes as the roots of the x/z quadratic (one sqrt + one
   division, zero asin/atan2/tan; the straddle/behind razors are closed
   forms too, and the behind case is culled before the arm — S_NEAR > 0).
   Mark ratio vs the oracle: 1.000x, and the plan arm keeps its win: the
   full-frame ratio went 0.90x -> 1.85x. The capsule's dual-tangent union
   now calls the SAME closed form per end ball (v78.2) — the module's
   binning is transcendental-free for every declared kind, and +,-,*,/
   are correctly rounded, so the bound is platform-bit-stable where the
   oracle's transcendentals were not (the outward slack stays as the
   coverage doctrine, pinned by RG2).
2. (v77 #2, the binning world-space quirk) FIXED on BOTH sides: binning
   runs in the CAMERA frame (prepFrame's oc = c − cam_pos) — the oracle's
   binPrimSphere and the generated arms take cam_pos, so an offset camera
   behaves identically in both modules. RG2's ray-truth battery now runs
   ALL cameras (origin + offset + inside-bounds), and the full-frame
   differential no longer needs the origin-camera restriction.

**The remaining honest seams** (documented, not hidden): the drawq plane
is outside the movie's hash chain BY DESIGN (the --dump-drawq byte
differential is its tier leg); the wire's capsule is world-z-aligned and
its box uniform (the 24 B row has no orientation/non-uniformity slot —
the ABI-8 host feed owns those, BY CONTRACT); the drawq capsule/box
bridge law itself is now SHIPPED and pinned (v79 — the bridge-truth
subtest, bit-exact); and the WGSL leg mirrors the ABI contract but has
no GPU host in the tree yet (naga validates it; the first wgpu consumer
lands with wave 4).

---

*opt::render is `compiler/src/opt/render.rs` + `compiler/src/opt/render_emit.rs` + the `lilac render` verb +
`runtime/src/test_render_gen.zig` + `runtime/src/test_render_demo.zig` + `runtime/src/drawq_plane.zig` +
`runtime/src/bench_render_ab.zig` + `scripts/render_gate.sh` + `scripts/render_demo_e2e.sh` +
`scripts/build_game.sh --render`. The generic
module remains, imported by the gate suite only — the oracle pattern, zero
runtime cost.*

## 13. v80/v81 — the Table-Driven Synthesis (the Feature Manifest)

The engine's feature surface had a N-file problem: adding a primitive, a
style node or an opcode meant touching 5-8 files across Rust, Zig, C and
the wire — every one of them a chance for the layers to disagree, and
every disagreement a silent-corruption class (a wire byte that means
`sphere` to the compiler and `capsule` to the runtime).

The fix is the single-source-of-truth declarative manifest:

    spec/render_spec.toml      THE Feature Manifest (committed)
    compiler/build.rs          the deterministic generator (cargo build runs it)

One `[[primitive]]` block (or `[[style_node]]`, or an `[[opcode]]` entry,
or a `[[host_intrinsic]]` row)
plus the handwritten math body it points at is now the WHOLE cost of a
feature. The generator stamps six artifacts, all committed at tracked
source paths (never OUT_DIR):

    compiler/src/gen_spec_registry.rs   PrimKind, wire bytes, solver
                                        routing, style limits, the opcode
                                        contracts
    compiler/src/gen_opcodes.rs         v81: THE VM OPCODE VOCABULARY — the
                                        OP_* constants, sig() forms, disasm
                                        mnemonics (glob-re-exported as
                                        codegen::OP_*: the constants moved
                                        from handwritten to generated
                                        without moving namespace-wise)
    compiler/src/gen_spec_gates.rs      the Rust differential gates
    runtime/src/gen_spec_registry.zig   the Zig registry + comptime
                                        cross-pins vs mosaic.zig's Kind AND
                                        core.zig's OP_* constants
    runtime/src/gen_gates.zig           the Zig gate harness (SPEC-1..8)
    runtime/src/gen_host_abi.zig        v82: THE HOST ABI REGISTRY — every
                                        `lila_*` export of lila_c.zig (+ the
                                        aot bridge's guarded installs) with
                                        its EXACT @typeName pin: SPEC-9's 188
                                        comptime signature pins make
                                        export/manifest drift a COMPILE error;
                                        SPEC-10/12 pin lila.h's decls (arg
                                        counts included), SPEC-11 pins the
                                        LilaBridge.cs DllImports — the C#/C
                                        mirrors stay handwritten, their
                                        drift stops being silent

### The four rules (why generated code stays debuggable)

* **R1 — commit readable generated files.** No hidden OUT_DIR magic; the
  generator writes ONLY when content changes (a no-op rebuild rewrites
  nothing, so cargo never loops). A spec change is a readable `git diff`
  of the exact synthesized Rust/Zig lines.
* **R2 — stamp spec line numbers.** Every generated enum variant, match
  arm and gate carries `// [spec/render_spec.toml:42]`. A type error in
  generated code points at the spec entry in seconds.
* **R3 — synthesize the gates beside the feature.** Every numeric limit
  auto-becomes a boundary probe driven through the REAL lexer+parser
  (max_bands: 8 parses / 9 refuses; quantize: 2..=256 edges); every
  primitive auto-becomes a wire-byte cross-pin against the HANDWRITTEN
  `mosaic.Kind` (comptime in the registry, SPEC-1 at runtime); the
  SPEC_HASH is stamped into BOTH registries and cross-pinned three ways
  (the Rust gate re-reads the committed Zig file; the gate script greps
  both; a half-regenerated tree fails before any pixel renders).
* **R4 — generate plumbing, never math.** The intersection solvers, the
  binning hulls, the style kernels stay handwritten where they always
  were (mosaic.zig, render_emit.rs). What the spec carries is ROUTING:
  wire bytes, solver NAMES, token semantics, limits, gate probes.

### The strictness (self-documenting by construction)

Unknown sections, unknown keys, wrong value types, duplicate names or
wire bytes, missing required keys — every one is a LOUD build error with
the spec line number. A malformed feature block fails `cargo build`, not
a rendered frame.

### What flows from the manifest today

* the prim vocabulary (sphere 0 / glow 7 / capsule 8 / box 5) — the
  single definition; `opt::render` re-exports the generated enum, the
  checker's slot table and the libyte trailer flow through it
* the host ABI (v82: 188 rows, 172 declared in lila.h, 66 P/Invoked in
  LilaBridge.cs) — the manifest owns every export's exact type string;
  the Rust registry carries HOST_ABI_COUNT/HOST_ABI_HASH and the name
  table, cross-pinned against the committed Zig registry (and grepped a
  third time by the gate script)
* the style limits (cel max_bands = 8, quantize 2..=256) — parser.rs
  reads the generated consts; the bash loudness probes AND the generated
  Rust boundary probes both pin them
* the manifest's routing columns (solver / wgsl_solver / bin / token) —
  render_manifest.json now carries them, so the HOST contract and the
  spec can no longer disagree
* the FULL opcode table (v81): all 224 wire bytes — every OP_* constant
  (now generated, glob-re-exported through codegen so nothing moved
  namespace-wise), every sig() operand form, every disasm mnemonic (the
  six legacy short forms ride the `disasm` key), and the AOT `tier`
  (all / c / llvm / bridge). The gates pin, per opcode: the constant
  (a 224-arm match — a hand-shadowed local const in codegen.rs fires
  it), the sig form, the mnemonic (injectivity included), the tier's
  word against the REAL backend sources (tier "all" but no cbackend
  OP_ arm = the gate names your forgotten arm with the spec line), and
  the Zig side: comptime @hasDecl/@field pins against core.zig's own
  OP_* table (SPEC-7) plus the opName mnemonic pin (SPEC-8) — which
  caught a REAL gap on its first run (core.opName had never been
  extended for OP_DRAWQ). 0x7E SIGNAL is the one reserved slot
  (never emitted, no Zig const; `reserved = true` skips its pins).
  DRAWQ keeps its pilot keys (wire_min_ver pinned against libyte.rs's
  version gate, the 6-value arity pin)

### The expansion path

Primitives and style nodes are LIVE (that was the "start small" rollout).
Next, in corpus-demand order: the full [[opcode]] table (the DRAWQ pilot
proved the gates), then [[host_intrinsic]] entries stamping the C#/C
interop headers, then WGSL solver dispatch emitted from `wgsl_solver`.
Each expansion reuses the same four rules; none of them can regress the
zero-bytes proof, because the spec never touches the .libyte — it only
declares what the layers must agree on.

---

## 14. v83 — OPT_RENDER v2: the Game-Specialized Renderer Synthesis

The four laws of section 0 said WHAT synthesis may not do; v2 answers
what it CAN when the game declares its world instead of its drawing.
The thesis: **rendering is a whole-program compilation target** — the
compiler inspects the game's static world constraints, derives a bespoke
rendering algorithm + backend tailored strictly to that game's math, and
emits zero-overhead Zig/WGSL/C glue, while the .libyte stays at zero
extra bytes and every differential gate keeps its bite.

```
  [.lila Source: world, entities, lighting, style, render]
                       |
                       v
  1. STRUCTURAL WORLD ANALYZER (render_analyze.rs)
     the six invariants + the structural hash (the cache key)
                       |
                       v
  2. RENDERING METHOD SYNTHESIZER (render_synth.rs)
     rules D1-D4 derive the custom pass graph + traversal
                       |
           +-----------+------------+
           v                        v
  3a. BACKEND EMIT            3b. THE GATE
      gen_render_plan.zig      test_render_v2.zig
      gen_pass_*.wgsl          mosaic_ref.zig (f64 oracle)
      lila_gpu_abi.h           RG-A..RG-D
```

### The declarative surface (what exists, never how to draw it)

```
world     { space: iso_2_5d;  camera: fixed_angle(35);  bounds: 128 96 24; }
entities  { terrain: static_grid(2048);  actors: dynamic_sprites(64);
            vfx: analytic_fields(32); }
lighting  { sun: directional(-4, -8, -3, soft_penumbra);
            lamps: dynamic_point(4); }
```

The space spellings are the lexer's (a leading digit splits the token):
`plane_2d` is 2D_plane, `iso_2_5d` is 2.5D_isometric. The existing
`style`/`render` blocks are unchanged and still own the analytic plane;
all five blocks are dev-time declarations — zero .libyte bytes (the
gate pins the cart identical with and without them).

### Stage 1 — the six invariants (render_analyze.rs)

| # | Invariant | Values | What it unlocks |
|---|-----------|--------|-----------------|
| 1 | Coordinate topology | plane_2d, iso_2_5d, heightmap, voxel_grid, free_3D | eliminates unused axes, perspective matrices, general traversal |
| 2 | Camera DOF | locked, translate_only, fixed_angle, free_6dof | screen-space reprojection, fixed-axis sort, horizon casting |
| 3 | Mutability partition | static fraction of declared rows | the D2 load-time bake + thin dynamic overlay |
| 4 | Cardinality & bounds | exact MAX_N per layer | u8/u16 indices, register-unrolled loops at N<=64 |
| 5 | Occlusion & depth order | painter_strict, monotonic_axis, arbitrary_3d | DELETES the Z-buffer when camera+topology guarantee order |
| 6 | Shading & light algebra | exact light count + style DAG | unrolled lights, the ONE fused epilogue |

The STRUCTURAL HASH is FNV-1a over exactly these six (never the cart's
bytes): gameplay and level edits keep the key, so the v2 artifacts copy
from cache in <1 ms (the <50 ms loop, measured); a structural edit
(topology, DOF class, a bound) re-derives. The angle in fixed_angle is
VISUAL, not structural — 35 and 40 degrees share a cache entry.

### Stage 2 — the derivation rules (render_synth.rs)

* **D1 topology -> traversal:** heightmap+tilt -> column-stepping horizon
  raycaster (zero triangles, zero Z-buffer); voxel_grid -> bitmask-
  skipping DDA; free_3D+dynamic_meshes -> MDI raster reading the SoA
  transforms directly; analytic_fields -> the v78 tiled solver REUSED
  (one generated solver, any mix of sphere/glow/capsule/box).
* **D2 mutability -> the split:** static rows > 50% of the declared
  volume -> PASS 0, a load-time bake; per-frame work is the dynamic
  overlay only.
* **D3 occlusion -> elimination:** painter_strict/monotonic_axis ->
  the depth buffer AND Hi-Z are DELETED (the passes never exist — not
  disabled); arbitrary_3d + multi-layer complexity -> a Hi-Z pre-pass.
* **D4 shading+style -> ONE epilogue:** the exact lights (unrolled in
  registers, zero light loops) + the style DAG compile to ONE
  register-resident chain — zero G-buffer, zero intermediate VRAM
  textures, zero post passes.

### Stage 3 — the artifacts + the gate

`gen_render_plan.zig` (the six invariants + the pass graph as
comptime-pinned constants; the @sizeOf/@offsetOf cross-pins against the
LIVE drawq.Row and mosaic SoA — RG-D), `gen_pass_<name>.wgsl` per
derived pass (naga-validated IN the compiler; zero runtime feature
flags — every line executes unconditionally for that game),
`lila_gpu_abi.h` (the C contract: the passes the rules deleted are
absent from the header, not disabled), `render_plan.json` (the
derivation report). All cached under the structural hash.

THE GATE (`runtime/src/test_render_v2.zig`, wired into
scripts/render_gate.sh step 4c):

* **RG-A structural:** the plan's pinned constants ARE the six
  invariants; the structural hash is the pinned cache key; the deleted
  passes are absent from the graph.
* **RG-B style oracle:** the plan's f32 epilogue (the WGSL kernel's
  line-for-line twin) vs `mosaic_ref.zig` — an INDEPENDENT f64
  reference with hand-written constants — every channel within 1 LSB
  (<= 0.0039) outside the boundary windows, ZERO disagreements anywhere,
  the quantize-boundary and cel-band-edge windows counted (the v1 RG3
  doctrine, one gate down).
* **RG-C determinism:** the chain is pure — same inputs, same bytes,
  twice; the sweep reruns bit-stable.
* **RG-D layout:** the plan's comptime pins hold against the live
  engine rows.

The v2 cache law is gate-pinned from both sides: a gameplay edit of the
demo cart must HIT, a structural edit (fixed_angle -> free_6dof) must
MISS and re-derive — the same edit flips D3's verdict (monotonic_axis
-> arbitrary_3d: the depth buffer returns).

### What is live vs scaffolded (the honest ledger)

LIVE end to end: the analyzer, the synthesizer, the structural cache,
the fused epilogue (WGSL kernel + Zig twin + f64 oracle, pinned), the
plan/ABI/JSON emission, and the analytic traversal (the v78 module —
byte-pinned by RG1). SCAFFOLDED (constants + loop structure, naga-
validated, math bodies riding the proven kernels): the raycast/dda/mdi/
hiz/bake kernels. Their pixel laws ride the analytic solver or the
draw3d pipeline the plan names; promoting each to its own generated
kernel is the wave-5 roadmap, gated the same way.

---

## 15. v85 — PRESENT: the deterministic display tail

**Thesis.** The analytic pass ends at a `Hit[]` plane — geometry, world
normals, accumulated glow — and the byte doctrine stops there (RG1-RG7
pin those bytes; the pixels are the host's). But a game engine is judged
by its frames. v84's reference presentation (the bench PPM tail) was a
floor-lambert + clamp: honest, and a smoke test — 1px jaggies on every
silhouette, posterized glow rings, clipped cores, crushed matte shading.
v85 makes the presentation a first-class module with the engine's own
laws: closed-form, allocation-free, strict-float, byte-deterministic.

**The module** (`runtime/src/present.zig`, ~800 lines incl. comments):

1. **Analytic coverage AA** — the signature trick. The pixel-center
   ray's distance to the quadric surface, LINEARIZED at the ray's
   closest approach (`e = -q(t*)/|grad f|`), is edge-exact for every
   smooth kind (for a sphere it degenerates to `r - ip` AT the rim —
   the only place it matters). Straight edges (boxes) use the grazing
   half-chord. Capped kinds are gated AXIALLY: the silhouette is the
   side (closest approach inside the slab) or ONE cap rim (beyond it) —
   never both (the ungated min() was the "black pillars" bug, caught by
   G-P9). Coverage `clamp(0.5 + e/rho)` with `rho` the pixel footprint
   in world units, ramped on BOTH sides (hit pixels ramp down; miss
   pixels borrow the neighbor's id and ramp up). No multisample, no
   blur, no history: the anti-aliasing is SOLVED, not sampled.
2. **Soft shadows, the 1D penumbra law** — occluder disc vs light disc:
   `occ = clamp((alpha + beta - gamma)/(2 alpha))`, visibilities
   multiplied in ascending id order. Elongated kinds evaluate the law
   at the closest SKELETON point (capsules ride the stadium, not a fat
   bounding ball). All from the cold rows + prep: ~10 flops + one sqrt
   per occluder per lit pixel, with the same reject the kernel uses.
3. **Glow-as-light** — the additive glow prims contribute a local
   diffuse fill (`R^2/(R^2 + d^2)` inverse-square-softened, the
   receiver's albedo as the response). A glow stops being a backdrop
   and starts motivating lighting: night scenes are lit by their lamps.
4. **Hemi + Lambert + Blinn-2^k + rim** — hemispherical ambient, the
   key, Blinn specular at exponent 2^k (k squarings — closed-form pow,
   bit-stable), rim `(1-N.V)^(2^m)` KISSED with the local fill's tint
   (warm rims near warm glows). Token-driven gloss: the cold row's
   `token` payload picks the material response (the orbs ride glossy).
5. **The filmic tail** — Narkowicz ACES fit (one fused div per channel:
   cores roll to white instead of clipping) + the 4x4 Bayer dither
   (fixed table, period 16, zero mean) before the 8-bit quantize.
6. **Linear depth fog** on the solid leg, before the glow composite.

**The gate** (`runtime/src/test_present.zig`, wired into
`scripts/render_gate.sh` leg 4a): G-P1 the ramp crosses 50% at the
analytic edge and matches 4x supersampling on the band; G-P2
determinism (twice, byte-identical); G-P3 the AA metric (squared
gradient energy drops, measured); G-P4 the tonemap (monotone, shoulder
pinned); G-P5 the dither (period, mean, bound); G-P6 the shading vs an
independent f64 twin within 1 LSB; G-P7 the penumbra (occludes, folds
deterministically); G-P8 the fill (inverse-square, warm-tinted);
G-P9 the axial-gate regression. Plus the bench's own probes: the
penumbra footprint (the law must visibly fire — > 1000 darkened pixels
on the demo scene) and the pixel-level id/lum checks.

**The screenshot** (`runner --ppm FILE`): any cart's LAST frame, its
own drawq plane -> the bridge's tiles (the same ABI hosts use) ->
`present.frame` -> P6. The engine could finally SHOW you its frames.

**The reference look** (bench `hero640.ppm`, the `presentScene()`
cart): a night corridor — a ground disc that catches the penumbrae,
vertical colonnade, three orbs each inside its own glow, crates, a far
beacon. Iterated against a vision model five times (the scores: 3 ->
5 -> 5.5 -> 6.5 -> "YES, a shipped stylized indie title frame"): the
key light must FACE the camera (-z: a +z key leaves the visible
hemisphere ambient-only — the "black pillars" lesson), the rim law's
sign is `-(n.vd)` (visible surfaces face AWAY from the view ray; the
wrong sign lit the whole scene to daylight), and a halo is not a lamp
(the emission kernel stays at R; the LIGHT falloff is inverse-square).

**Honest limits (v85).** The presentation is the CPU reference path;
the WGSL epilogue twin (the same AA/tonemap/dither math in the
generated GPU passes) is the v86 emit. The glow's own occlusion
(a glow behind a solid still adds — bloom-like, tonemapped in check)
and true contact AO remain future style nodes. The bench scene's art
direction is deliberately literal — the knobs are the `Style` struct,
all f32 literals, all deterministic.
