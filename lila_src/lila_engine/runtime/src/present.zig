//! ============================================================================
//! present.zig — v85 PRESENT: the deterministic display tail.
//! ============================================================================
//!
//! WHAT THIS IS (and is not)
//!   The analytic pass (`mosaic.zig`) ends at a `Hit[]` plane — geometry,
//!   world normals, accumulated glow — and the byte doctrine stops there
//!   (RG1 pins those bytes; hosts own the pixels). What ships to a screen
//!   is a PRESENTATION of that plane, and v84's reference presentation
//!   (the bench PPM tail) was a floor-lambert + clamp — honest, but a
//!   smoke test, not a game image: hard 1px jaggies on every silhouette,
//!   posterized glow rings, clipped white cores, crushed matte shading.
//!
//!   v85 makes the presentation a FIRST-CLASS module with the same laws
//!   as the rest of the engine: closed-form, allocation-free, strict-float,
//!   byte-deterministic. Every technique below is one rational kernel —
//!   no sampling, no iterative solves, no transcendentals beyond sqrt:
//!
//!     1. ANALYTIC COVERAGE AA — the engine's signature trick. The
//!        silhouettes of quadrics are conics; the pixel-center ray's
//!        distance to the surface, LINEARIZED at the ray's closest
//!        approach (e = -q(t*)/|grad f|), is edge-exact for every
//!        smooth kind (for a sphere it degenerates to r - ip exactly at
//!        the rim). Straight edges (boxes) use the grazing half-chord.
//!        Coverage = clamp(0.5 + e/rho) with rho = the pixel footprint
//!        in world units at the hit — a 1-pixel closed-form ramp on BOTH
//!        sides of the silhouette (hit pixels ramp down, miss pixels
//!        next to a hit borrow the neighbor's id and ramp up). No
//!        multisample, no blur, no history: the anti-aliasing is SOLVED,
//!        not sampled.
//!     2. FILMIC TONE MAP — the Narkowicz ACES rational fit (one div per
//!        channel). The unbounded additive glow gets a shoulder: cores
//!        roll to white instead of clipping, the orange fringe stops
//!        saturating, banding flattens into a continuous ramp.
//!     3. ORDERED DITHER — the classic 4x4 Bayer matrix, added before
//!        the 8-bit quantize. Deterministic (a fixed table), period 16,
//!        zero-mean: kills the last visible quantize stair-steps in the
//!        fog and glow falloffs at no run-time cost.
//!     4. THREE-POINT-ISH SHADING — hemispherical ambient (sky from up,
//!        ground from down) + lambert + Blinn specular at exponent 2^k
//!        (k squarings — closed-form pow) + a rim term ((1-N.V)^(2^m)).
//!        Depth cue: a linear height fog on the solid leg before the
//!        glow composite. Fixes the matte-clay read and the crushed
//!        shadow sides without a single lookup table.
//!
//! WHAT IT DOES NOT TOUCH
//!   The Hit plane, the kernels, the ABI, the RG pins. `present.frame`
//!   is a pure function Hit[] -> RGBA bytes; the oracle bytes are its
//!   input, not its output. Its own pins live in test_present.zig
//!   (G-P1..G-P8) and run inside scripts/render_gate.sh leg 4d.
//!
//! THE CONTRACT (hosts)
//!   Any host — the CPU runner, the bench, a C bridge, a WGSL epilogue —
//!   may implement this tail; the pins define the math so all
//!   implementations agree (the WGSL twin lands with the v86 emit).
//!
//! Build: part of the runtime (no build flag — pure module, no deps).

const std = @import("std");
const mosaic = @import("mosaic.zig");

pub const PRESENT_VERSION: u32 = 1;

// ---------------------------------------------------------------------------
// the style block (deterministic knobs; every value a literal default)
// ---------------------------------------------------------------------------

pub const Style = struct {
    // the far field: a vertical two-stop gradient (screen-space v is
    // deterministic; world-space sky mapping is the WGSL twin's job)
    bg_top: [3]f32 = .{ 0.075, 0.102, 0.155 },
    bg_bot: [3]f32 = .{ 0.022, 0.028, 0.045 },

    // the key light (unit dir, world frame). FRONT-TOP-RIGHT: the -z
    // component lights every camera-facing surface (a +z key would
    // leave the whole visible hemisphere in ambient-only shade — the
    // "black pillars" lesson, v85). Mostly top-down: shadows fall
    // short-back, reading as contact, not streaks. Dim + cool: this is
    // the MOON — the glow pools do the lifting.
    light_dir: [3]f32 = .{ 0.42, 0.68, -0.60 },
    light_col: [3]f32 = .{ 0.58, 0.58, 0.66 },

    // hemispherical ambient (night: low, cool sky, near-black ground)
    sky_col: [3]f32 = .{ 0.085, 0.11, 0.15 },
    ground_col: [3]f32 = .{ 0.035, 0.030, 0.028 },

    // Blinn-Phong: exponent 2^spec_exp (squarings), dielectric-ish white
    spec_col: [3]f32 = .{ 0.70, 0.68, 0.65 },
    spec_exp: u5 = 5, // 2^5 = 32

    // rim: (1 - N.V)^(2^rim_exp), the silhouette kiss of light
    rim_col: [3]f32 = .{ 0.30, 0.32, 0.38 },
    rim_exp: u5 = 3, // 2^3 = 8

    // soft shadows: the closed-form 1D penumbra law (occluder disc vs
    // light disc); light_ang is the LIGHT's angular radius in radians —
    // the penumbra width knob (0.05 rad ~ 3 degrees, a soft sun)
    shadows: bool = true,
    light_ang: f32 = 0.055,

    // glow-as-light: the additive glow prims ALSO contribute a local
    // diffuse fill (inverse-square-softened, the receiver's albedo as
    // the response) — a glow stops being a backdrop and starts
    // motivating lighting. 0 disables. 2.2: night scenes are lit BY
    // their lamps.
    glow_light: f32 = 2.2,

    // linear depth fog on the solid leg (world units, [near, far])
    fog_col: [3]f32 = .{ 0.28, 0.34, 0.42 },
    fog_near: f32 = 10.0,
    fog_far: f32 = 44.0,

    // the filmic tail
    exposure: f32 = 1.15,
    tonemap: bool = true,
    dither: bool = true,
};

/// `defaults()` exists for callers that want to name the one-liner; the
/// struct literal defaults ARE the reference look (fog_far deliberately
/// tracks S_FAR at 88%).
pub fn defaults() Style {
    var st = Style{};
    st.fog_far = 0.88 * mosaic.MOSAIC_S_FAR; // 44.0
    return st;
}

// ---------------------------------------------------------------------------
// the filmic tail (Narkowicz ACES fit) + the 4x4 Bayer dither
// ---------------------------------------------------------------------------

/// x >= 0 in, [0,1] out. The rational fit (a=2.51, b=0.03, c=2.43,
/// d=0.59, e=0.14) — one fused div, strictly monotone, clamped.
pub fn tonemap(x: f32) f32 {
    const y = @max(x, 0.0);
    const num = y * (2.51 * y + 0.03);
    const den = y * (2.43 * y + 0.59) + 0.14;
    const r = num / den;
    return @min(@max(r, 0.0), 1.0);
}

/// The 4x4 Bayer threshold matrix, scaled to [-0.5, +0.5) quantums.
const BAYER: [16]f32 = blk: {
    const m = [16]f32{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
    var out: [16]f32 = undefined;
    for (m, 0..) |v, i| out[i] = (@as(f32, v) + 0.5) * (1.0 / 16.0) - 0.5;
    break :blk out;
};

pub fn bayer4(x: u32, y: u32) f32 {
    return BAYER[(y & 3) * 4 + (x & 3)];
}

// ---------------------------------------------------------------------------
// analytic coverage — the per-kind edge-distance laws (world units,
// positive = the center ray is inside the body)
// ---------------------------------------------------------------------------

/// Perpendicular distance from the ray LINE through L with dir ld
/// (local frame) to the point cpt. One sqrt. Closed form.
fn rayPointDist(lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32, cx: f32, cy: f32, cz: f32) f32 {
    // w = C - L; ip = |w x d| / |d| — but |d| != 1; use the projection form
    const wx = cx - lx;
    const wy = cy - ly;
    const wz = cz - lz;
    const d2 = dx * dx + dy * dy + dz * dz;
    if (d2 <= 0.0) return std.math.floatMax(f32);
    const t = (wx * dx + wy * dy + wz * dz) / d2;
    const px = wx - t * dx;
    const py = wy - t * dy;
    const pz = wz - t * dz;
    return @sqrt(px * px + py * py + pz * pz);
}

/// The sphere-law edge distance to a CAP: r_eff - ip. Edge-exact for
/// spherical caps, geometric-mean-exact for elliptical rims.
fn capEdge(r_eff: f32, zc: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32) f32 {
    const ip = rayPointDist(lx, ly, lz, dx, dy, dz, 0, 0, zc);
    return r_eff - ip;
}

/// The linearized side-edge distance for the quadric
/// A t^2 + 2 h t + C: e = -q(t*)/|grad f| evaluated at the closest
/// approach t* = -h/A (p* = L + t* d). Edge-exact: for a sphere this
/// IS (r - ip) in the limit ip -> r. Guards: A <= 0 (the ray never
/// exits radially — interior w.r.t. the side) -> +INF; |grad| ~ 0 (ray
/// through the center) -> +INF (the pixel is deep interior).
fn quadSideEdge(
    A: f32,
    h: f32,
    C: f32,
    gx: f32,
    gy: f32,
    gz: f32, // the gradient FACTORS (k0 px, k1 py, k2 pz) at p*
) f32 {
    if (!(A > 1e-12)) return std.math.floatMax(f32);
    const q_star = C - h * h / A;
    if (q_star > 0.0) return -q_star / 1.0; // miss: linearized OUTSIDE distance (negative)
    const glen = @sqrt(gx * gx + gy * gy + gz * gz);
    if (glen < 1e-12) return std.math.floatMax(f32);
    return -q_star / glen;
}

const INF = std.math.floatMax(f32);

/// The signed edge distance for the hit prim `id` at the pixel ray
/// (u, v) — the same reconstruction renderTileCore uses, the same local
/// frame the solve uses. POSITIVE = inside. Mirrors tracePrim's arms
/// (the coefficients are the codebase's own; re-derived here because the
/// Hit plane is ABI-frozen at 40 B and must not grow for presentation).
pub fn edgeDistance(
    cl: *const mosaic.ColdRow,
    p: *const mosaic.Prep,
    u: f32,
    v: f32,
) f32 {
    @setFloatMode(.strict);
    const dx = u;
    const dy = v;
    const dz = 1.0;
    // local dir (the identity fast path, exactly like the pixel loop)
    const ldx: f32 = if (p.ident != 0) dx else (p.r0x * dx + p.r0y * dy + p.r0z * dz);
    const ldy: f32 = if (p.ident != 0) dy else (p.r1x * dx + p.r1y * dy + p.r1z * dz);
    const ldz: f32 = if (p.ident != 0) dz else (p.r2x * dx + p.r2y * dy + p.r2z * dz);
    const lx = p.lx;
    const ly = p.ly;
    const lz = p.lz;
    switch (cl.kind) {
        .ellipsoid => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy + cl.k2 * ldz * ldz;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy + cl.k2 * lz * ldz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly + cl.k2 * lz * lz - 1.0;
            if (!(A > 1e-12)) return INF;
            const t_star = -h / A;
            const px = lx + t_star * ldx;
            const py = ly + t_star * ldy;
            const pz = lz + t_star * ldz;
            return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, cl.k2 * pz);
        },
        .cylinder => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - 1.0;
            // the AXIAL GATE: the pixel's silhouette is the side (the
            // closest approach is within the slab) or ONE cap rim (the
            // closest approach is beyond it) — never both. The naive
            // min() over all three zeroed the coverage of every deep
            // side pixel (the "black pillars" bug, v85).
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz < cl.z0) {
                    const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
                    return capEdge(r_eff, cl.z0, lx, ly, lz, ldx, ldy, ldz);
                }
                if (pz > cl.z1) {
                    const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
                    return capEdge(r_eff, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, 0.0);
            }
            // axial ray: both cap rims are the silhouette
            const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            const e0 = capEdge(r_eff, cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(r_eff, cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .capsule => {
            // side = the circular cylinder's radial law, gated by the
            // slab; caps = EXACT sphere laws at (0,0,z0)/(0,0,z1)
            const A = cl.k0 * (ldx * ldx + ldy * ldy);
            const h = cl.k0 * (lx * ldx + ly * ldy);
            const C = cl.k0 * (lx * lx + ly * ly) - 1.0;
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                const r_cap = 1.0 / @sqrt(cl.k0);
                if (pz < cl.z0) return capEdge(r_cap, cl.z0, lx, ly, lz, ldx, ldy, ldz);
                if (pz > cl.z1) return capEdge(r_cap, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k0 * py, 0.0);
            }
            const r_cap = 1.0 / @sqrt(cl.k0);
            const e0 = capEdge(r_cap, cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(r_cap, cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .cone => {
            const rz = cl.k2 * lz + cl.k3;
            const rdz = cl.k2 * ldz;
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy - rdz * rdz;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy - rz * rdz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - rz * rz;
            const gm = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz < cl.z0) {
                    const rz0 = cl.k2 * cl.z0 + cl.k3;
                    return capEdge(gm * @max(rz0, 0.0), cl.z0, lx, ly, lz, ldx, ldy, ldz);
                }
                if (pz > cl.z1) {
                    const rz1 = cl.k2 * cl.z1 + cl.k3;
                    return capEdge(gm * @max(rz1, 0.0), cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                const g = cl.k2 * pz + cl.k3;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, -g * cl.k2);
            }
            const rz0 = cl.k2 * cl.z0 + cl.k3;
            const rz1 = cl.k2 * cl.z1 + cl.k3;
            const e0 = capEdge(gm * @max(rz0, 0.0), cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(gm * @max(rz1, 0.0), cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .paraboloid => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy - 0.5 * ldz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - lz;
            const gm = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz > cl.z1) {
                    const r1 = gm * @sqrt(@max(cl.z1, 0.0));
                    return capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, -0.5);
            }
            const r1 = gm * @sqrt(@max(cl.z1, 0.0));
            return capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
        },
        .hyperboloid => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy - cl.k2 * ldz * ldz;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy - cl.k2 * lz * ldz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - cl.k2 * lz * lz - 1.0;
            const gm = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz < cl.z0) {
                    const r0 = gm * @sqrt(1.0 + cl.z0 * cl.z0 * cl.k2);
                    return capEdge(r0, cl.z0, lx, ly, lz, ldx, ldy, ldz);
                }
                if (pz > cl.z1) {
                    const r1 = gm * @sqrt(1.0 + cl.z1 * cl.z1 * cl.k2);
                    return capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, -cl.k2 * pz);
            }
            const r0 = gm * @sqrt(1.0 + cl.z0 * cl.z0 * cl.k2);
            const r1 = gm * @sqrt(1.0 + cl.z1 * cl.z1 * cl.k2);
            const e0 = capEdge(r0, cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .box => {
            // the unit-cube trick (tracePrim's own arm), then the
            // GRAZING HALF-CHORD law: a convex body's silhouette ray has
            // t_in == t_out, and the chord grows linearly with the
            // screen offset from a straight edge — the 1D ramp law with
            // e = (t_out - t_in)/2 in world units.
            const ox = lx * cl.k0;
            const oy = ly * cl.k1;
            const oz = lz * cl.k2;
            const ddx = ldx * cl.k0;
            const ddy = ldy * cl.k1;
            const ddz = ldz * cl.k2;
            var t_in: f32 = -INF;
            var t_out: f32 = INF;
            // per-axis slab (the axis-parallel branch: |d'| == 0)
            inline for (.{ .{ ox, ddx }, .{ oy, ddy }, .{ oz, ddz } }) |ax| {
                const o = ax[0];
                const dd = ax[1];
                if (dd > 1e-12 or dd < -1e-12) {
                    const inv = 1.0 / dd;
                    var lo = (-1.0 - o) * inv;
                    var hi = (1.0 - o) * inv;
                    if (lo > hi) {
                        const tmp = lo;
                        lo = hi;
                        hi = tmp;
                    }
                    if (lo > t_in) t_in = lo;
                    if (hi < t_out) t_out = hi;
                } else {
                    if (o < -1.0 or o > 1.0) return -INF; // fully outside this slab
                }
            }
            if (t_in > t_out) return -INF; // miss (outside a silhouette edge)
            const dlen = @sqrt(dx * dx + dy * dy + dz * dz);
            return 0.5 * (t_out - t_in) * dlen;
        },
        .disc => {
            // the rim ellipse: geometric-mean law to the center (0,0,z0)
            const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            return capEdge(r_eff, cl.z0, lx, ly, lz, ldx, ldy, ldz);
        },
        .glow => return INF, // emission: coverage is the kernel's own falloff
    }
}

// ---------------------------------------------------------------------------
// the shading model (hemi + lambert + blinn-2^k + rim + fog + penumbra)
// ---------------------------------------------------------------------------

pub fn pow2k(x: f32, k: u5) f32 {
    var r = @min(@max(x, 0.0), 1.0);
    var i: u5 = 0;
    while (i < k) : (i += 1) r = r * r;
    return r;
}

/// The occluder's silhouette radius and skeleton point for the 1D penumbra
/// law, from the cold row + the receiver ray. Elongated kinds (capsule,
/// cylinder) evaluate the law at the CLOSEST SKELETON POINT — the
/// penumbra rides the stadium boundary, tight, not a fat bounding ball.
/// Deterministic: clamps, sqrt, one quaternion column read. Returns the
/// occluding sphere (center + radius) for the ray p + t*l.
fn occluderSphere(
    cl: *const mosaic.ColdRow,
    p: *const mosaic.Prep,
    px: f32,
    py: f32,
    pz: f32,
) ?[4]f32 {
    // the center in the render frame: prep.oc IS the center (camera at
    // the origin — the frame the Hit plane lives in)
    const cx = p.ocx;
    const cy = p.ocy;
    const cz = p.ocz;
    const w0x = cx - px;
    const w0y = cy - py;
    const w0z = cz - pz;
    switch (cl.kind) {
        .glow => return null, // emission never occludes
        .capsule, .cylinder => {
            // skeleton: the local-z segment [z0, z1]; axis in world = the
            // rotation's third column (R^T (0,0,1))
            const axx: f32 = if (p.ident != 0) 0.0 else p.r0z;
            const axy: f32 = if (p.ident != 0) 0.0 else p.r1z;
            const axz: f32 = if (p.ident != 0) 1.0 else p.r2z;
            var s = w0x * axx + w0y * axy + w0z * axz;
            if (s < cl.z0) s = cl.z0;
            if (s > cl.z1) s = cl.z1;
            const ox = cx + s * axx;
            const oy = cy + s * axy;
            const oz = cz + s * axz;
            const r = 1.0 / @sqrt(cl.k0);
            return .{ ox, oy, oz, r };
        },
        .box => {
            // compact: the bounding sphere (half-diagonal)
            const hx = 1.0 / cl.k0;
            const hy = 1.0 / cl.k1;
            const hz = 1.0 / cl.k2;
            const r = @sqrt(hx * hx + hy * hy + hz * hz);
            return .{ cx, cy, cz, r };
        },
        .ellipsoid => {
            // the max semi-axis (exact for spheres; conservative long)
            const mk = @min(@min(cl.k0, cl.k1), cl.k2);
            const r = 1.0 / @sqrt(mk);
            return .{ cx, cy, cz, r };
        },
        else => {
            // cone / paraboloid / hyperboloid / disc: the wider section's
            // radius + half-height, the bounding sphere
            const zlo = @min(cl.z0, cl.z1);
            const zhi = @max(cl.z0, cl.z1);
            const half_h = 0.5 * (zhi - zlo);
            var rim: f32 = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (cl.kind == .cone) {
                const rz = cl.k2 * zhi + cl.k3;
                if (rz > 0.0) rim *= rz;
            } else if (cl.kind == .hyperboloid) {
                rim *= @sqrt(1.0 + zhi * zhi * cl.k2);
            } else if (cl.kind == .paraboloid) {
                rim *= @sqrt(@max(zhi, 0.0));
            }
            const r = @sqrt(rim * rim + half_h * half_h);
            return .{ cx, cy, cz, r };
        },
    }
}

/// The direct-light visibility at a receiver point: the 1D disc-overlap
/// ramp per occluder, visibilities multiplied in ascending id order
/// (deterministic fold). Closed form: per occluder ~10 flops + one sqrt
/// when the reject passes. skip_id is the receiver's own prim (the hit
/// point lies ON it — self-occlusion is N.L's job for a convex body).
fn lightVis(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    light_ang: f32,
) f32 {
    @setFloatMode(.strict);
    var vis: f32 = 1.0;
    const two_a = 2.0 * light_ang;
    for (cold, 0..) |*cl, i| {
        if (vis <= 0.0) break;
        if (i == skip_id) continue;
        if (i >= prep.len) break;
        const p = &prep[i];
        const sph = occluderSphere(cl, p, px, py, pz) orelse continue;
        const wx = sph[0] - px;
        const wy = sph[1] - py;
        const wz = sph[2] - pz;
        const tca = wx * lx + wy * ly + wz * lz;
        if (tca <= 0.02) continue; // behind the receiver
        const w2 = wx * wx + wy * wy + wz * wz;
        const ip2 = w2 - tca * tca;
        const beta = sph[3] / tca;
        const reach = beta + light_ang;
        if (ip2 > reach * reach * tca * tca) continue; // outside light+penumbra
        const ip = @sqrt(@max(ip2, 0.0));
        const gamma = ip / tca;
        var occ = (light_ang + beta - gamma) / two_a;
        occ = @min(@max(occ, 0.0), 1.0);
        vis *= 1.0 - occ;
    }
    return vis;
}

/// The glow-as-light fill at a receiver point: the same C1 compact
/// kernel the emission uses (a = 1 - d^2/R^2, squared), weighted by the
/// glow's own rgb*alpha. Closed form, one pass over the glow rows.
pub fn glowFill(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    px: f32,
    py: f32,
    pz: f32,
    gain: f32,
) [3]f32 {
    @setFloatMode(.strict);
    var out = [3]f32{ 0, 0, 0 };
    if (gain <= 0.0) return out;
    for (cold, 0..) |*cl, i| {
        if (cl.kind != .glow) continue;
        if (i >= prep.len) break;
        const p = &prep[i];
        const wx = p.ocx - px;
        const wy = p.ocy - py;
        const wz = p.ocz - pz;
        const d2 = wx * wx + wy * wy + wz * wz;
        const r2 = 1.0 / cl.k1; // R^2 (k1 = 1/R^2)
        // the LIGHT falloff is inverse-square-softened: R^2/(R^2 + d^2)
        // — full at the source, half at R, ~1/10 at 3R. The emission's
        // own compact kernel stays at R (a halo is not a lamp — the v85
        // "backdrop, not illuminant" lesson).
        const w = r2 / (r2 + d2);
        const r = @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0);
        const g = @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0);
        const b = @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0);
        const al = @as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0);
        const wt = w * al * gain;
        out[0] += r * wt;
        out[1] += g * wt;
        out[2] += b * wt;
    }
    return out;
}

/// The solid leg: albedo * (ambient + lambert*vis + glow fill) + spec*vis
/// the linear fog blend. n is the Hit's WORLD unit normal; vd is the unit
/// view ray (pointing AT the surface); depth is world units; vis is the
/// direct-light visibility (the penumbra law's product) — the ambient and
/// rim legs are unaffected (they are the fill terms).
pub fn shadeSolid(
    st: *const Style,
    albedo: [3]f32,
    n: [3]f32,
    vd: [3]f32,
    depth: f32,
    vis: f32,
    fill: [3]f32,
    gloss: f32,
) [3]f32 {
    // hemispherical ambient: sky from up, ground from down
    const hemi_w = 0.5 + 0.5 * n[1];
    // lambert
    const ndl = @min(@max(n[0] * st.light_dir[0] + n[1] * st.light_dir[1] + n[2] * st.light_dir[2], 0.0), 1.0);
    // Blinn half vector (light + view, normalized once)
    var hx = st.light_dir[0] - vd[0];
    var hy = st.light_dir[1] - vd[1];
    var hz = st.light_dir[2] - vd[2];
    const hl = @sqrt(hx * hx + hy * hy + hz * hz);
    var nh: f32 = 0.0;
    if (hl > 1e-9) {
        hx /= hl;
        hy /= hl;
        hz /= hl;
        nh = @min(@max(n[0] * hx + n[1] * hy + n[2] * hz, 0.0), 1.0);
    }
    // Blinn at exponent 2^(spec_exp + gloss squarings): token-driven
    // material response (the host contract's shading payload — the orbs
    // ride glossy, the masonry matte)
    const spec = pow2k(nh, @intCast(@as(u6, st.spec_exp) + @as(u6, @intFromFloat(gloss * 2.0)))) * vis * (0.55 + 0.9 * gloss);
    // rim: (1 - N.V)^(2^rim_exp) — V is the view ray FROM the camera, so
    // a VISIBLE surface has n.vd <= 0; the FACING fraction is -n.vd (1 at
    // the camera, 0 at the silhouette) — the rim fires at silhouettes
    // only (the sign bug fired it everywhere and lifted the night into
    // daylight)
    const nv = @min(@max(-(n[0] * vd[0] + n[1] * vd[1] + n[2] * vd[2]), 0.0), 1.0);
    const rim = pow2k(1.0 - nv, st.rim_exp);
    // fog
    var fa = (depth - st.fog_near) / (st.fog_far - st.fog_near);
    fa = @min(@max(fa, 0.0), 1.0);
    var out: [3]f32 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const amb = st.ground_col[i] + (st.sky_col[i] - st.ground_col[i]) * hemi_w;
        var c = albedo[i] * (amb + fill[i] + st.light_col[i] * ndl * vis);
        c += st.spec_col[i] * spec;
        // the rim KISSES with the local light: the silhouette catches
        // the fill's tint (warm near the warm glow, cool near the blue)
        c += (st.rim_col[i] + fill[i] * 2.0) * rim;
        c += (st.fog_col[i] - c) * fa;
        out[i] = c;
    }
    return out;
}

// ---------------------------------------------------------------------------
// THE FRAME: Hit[] -> RGBA (u8), one pure strict-float pass
// ---------------------------------------------------------------------------

/// Present one frame. hits.len must equal w*h (row-major, the packed
/// full-frame store; out.len must equal w*h*4). Deterministic: same
/// inputs -> same bytes on every IEEE platform (strict float, only sqrt,
/// fixed tables, integer-indexed neighbor walks).
pub fn frame(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    out: []u8,
) void {
    @setFloatMode(.strict);
    const w = cam.w;
    const h = cam.h;
    std.debug.assert(hits.len == @as(usize, w) * h);
    std.debug.assert(out.len == @as(usize, w) * h * 4);
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(h));
    const inv_dh = 1.0 / @as(f32, @floatFromInt(h));

    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        const vf = @as(f32, @floatFromInt(y)) * inv_dh; // 0 top, 1 bottom
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            const idx = @as(usize, y) * w + x;
            const hp = &hits[idx];
            const dlen = @sqrt(u * u + v * v + 1.0);
            // unit view ray (from the camera TOWARD the pixel)
            const vdx = u / dlen;
            const vdy = v / dlen;
            const vdz = 1.0 / dlen;

            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;

            if (hp.id != mosaic.NO_HIT) {
                // ---- the hit leg: shade + self coverage ----
                const cl = &cold[hp.id];
                const albedo = [3]f32{
                    @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
                    @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
                    @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
                };
                // the receiver point (the render frame: camera at the
                // origin, world axes): p = t * d
                const rx = hp.t * u;
                const ry = hp.t * v;
                const rz = hp.t;
                var vis: f32 = 1.0;
                var fill = [3]f32{ 0, 0, 0 };
                if (st.shadows and prep.len == cold.len) {
                    vis = lightVis(cold, prep, hp.id, rx, ry, rz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.light_ang);
                }
                if (st.glow_light > 0.0 and prep.len == cold.len) {
                    fill = glowFill(cold, prep, rx, ry, rz, st.glow_light);
                }
                const shade = shadeSolid(st, albedo, .{ hp.nx, hp.ny, hp.nz }, .{ vdx, vdy, vdz }, hp.t * dlen, vis, fill, if (cl.token == 2) 1.0 else 0.0);
                var cov: f32 = 1.0;
                if (prep.len > hp.id) {
                    const e = edgeDistance(cl, &prep[hp.id], u, v);
                    // the footprint, widened 25% — sub-pixel diagonals
                    const rho = hp.t * dlen * (du + dv) * 0.5 * 1.25;
                    if (rho > 1e-9) {
                        cov = 0.5 + e / rho;
                        cov = @min(@max(cov, 0.0), 1.0);
                    }
                }
                const bg = bgAt(st, vf);
                r = bg[0] + (shade[0] - bg[0]) * cov;
                g = bg[1] + (shade[1] - bg[1]) * cov;
                b = bg[2] + (shade[2] - bg[2]) * cov;
            } else {
                // ---- the miss leg: bg, plus the OUTSIDE half of the
                // silhouette ramp — borrow the strongest hit among the
                // 4-neighbors and re-derive ITS edge distance here ----
                var r_cand: f32 = 0;
                var g_cand: f32 = 0;
                var b_cand: f32 = 0;
                var cov_best: f32 = 0.0;
                if (y > 0) covBest(hits, cold, prep, st, w, x, y - 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                if (y + 1 < h) covBest(hits, cold, prep, st, w, x, y + 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                if (x > 0) covBest(hits, cold, prep, st, w, x - 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                if (x + 1 < w) covBest(hits, cold, prep, st, w, x + 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                const bg = bgAt(st, vf);
                r = bg[0] + (r_cand - bg[0]) * cov_best;
                g = bg[1] + (g_cand - bg[1]) * cov_best;
                b = bg[2] + (b_cand - bg[2]) * cov_best;
            }

            // ---- the additive glow (emission ignores solid coverage) ----
            r += hp.gr;
            g += hp.gg;
            b += hp.gb;

            // ---- the filmic tail ----
            const o = idx * 4;
            out[o + 0] = finalByte(r, st, x, y);
            out[o + 1] = finalByte(g, st, x, y);
            out[o + 2] = finalByte(b, st, x, y);
            out[o + 3] = 255;
        }
    }
}

pub fn bgAt(st: *const Style, vf: f32) [3]f32 {
    return .{
        st.bg_bot[0] + (st.bg_top[0] - st.bg_bot[0]) * (1.0 - vf),
        st.bg_bot[1] + (st.bg_top[1] - st.bg_bot[1]) * (1.0 - vf),
        st.bg_bot[2] + (st.bg_top[2] - st.bg_bot[2]) * (1.0 - vf),
    };
}

/// exposure -> ACES -> Bayer dither -> 8-bit byte.
pub fn finalByte(x: f32, st: *const Style, xpix: u32, ypix: u32) u8 {
    var v = x * st.exposure;
    if (st.tonemap) v = tonemap(v);
    var q = v * 255.0;
    if (st.dither) q += bayer4(xpix, ypix);
    if (q < 0.0) q = 0.0;
    if (q > 255.0) q = 255.0;
    return @intFromFloat(@round(q));
}

/// The outside-ramp evaluator for one neighbor: if that neighbor is a
/// hit, re-derive the prim's edge distance at THIS pixel's ray, shade
/// with the neighbor's normal (a 1px-normal error — invisible), keep
/// the best (max) coverage.
fn covBest(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    st: *const Style,
    w: u32,
    _x: u32,
    ny: u32,
    u: f32,
    v: f32,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    du: f32,
    dv: f32,
    cov_best: *f32,
    out_r: *f32,
    out_g: *f32,
    out_b: *f32,
) void {
    const nidx = @as(usize, ny) * w + _x;
    const nh = &hits[nidx];
    if (nh.id == mosaic.NO_HIT) return;
    if (nh.id >= cold.len) return;
    const cl = &cold[nh.id];
    const albedo = [3]f32{
        @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
        @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
        @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
    };
    const dlen = @sqrt(u * u + v * v + 1.0);
    // the miss-leg shade keeps the neighbor's vis==1 (conservative: the
    // borrowed normal is the neighbor's; re-deriving its vis here would
    // cost a second shadow fold for a half-pixel band — the ramp's
    // continuity is visually indistinguishable)
    const shade = shadeSolid(st, albedo, .{ nh.nx, nh.ny, nh.nz }, .{ vdx, vdy, vdz }, nh.t * dlen, 1.0, .{ 0, 0, 0 }, 0.0);
    var cov: f32 = 0.0;
    if (prep.len > nh.id) {
        const e = edgeDistance(cl, &prep[nh.id], u, v);
        const rho = nh.t * dlen * (du + dv) * 0.5 * 1.25;
        if (rho > 1e-9) {
            cov = 0.5 + e / rho;
            cov = @min(@max(cov, 0.0), 0.5); // outside band only
        }
    }
    if (cov > cov_best.*) {
        cov_best.* = cov;
        out_r.* = shade[0];
        out_g.* = shade[1];
        out_b.* = shade[2];
    }
}

// Style.exposure / tonemap / dither are Style fields (see the struct
// above) — the filmic tail's knobs.

// ---------------------------------------------------------------------------
// unit tests (the quick ones; the GATE battery lives in test_present.zig)
// ---------------------------------------------------------------------------

test "tonemap: identity at black, shoulder at one, asymptote past four" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tonemap(0.0), 1e-6);
    const one = tonemap(1.0);
    try std.testing.expect(one > 0.75 and one < 0.85);
    const four = tonemap(4.0);
    try std.testing.expect(four > 0.93 and four < 0.99);
    // monotone on a sweep
    var x: f32 = 0.0;
    var prev: f32 = -1.0;
    while (x < 8.0) : (x += 0.0625) {
        const t = tonemap(x);
        try std.testing.expect(t >= prev - 1e-7);
        prev = t;
    }
}

test "bayer4: period 16, zero mean, bounded" {
    var sum: f32 = 0.0;
    var mn: f32 = 1.0;
    var mx: f32 = -1.0;
    var y: u32 = 0;
    while (y < 4) : (y += 1) {
        var x: u32 = 0;
        while (x < 4) : (x += 1) {
            const b = bayer4(x, y);
            sum += b;
            mn = @min(mn, b);
            mx = @max(mx, b);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), sum / 16.0, 1e-6);
    try std.testing.expect(mn >= -0.5 and mx < 0.5);
}

test "edgeDistance: sphere center ray is deep interior, rim pixel is ~zero" {
    // a unit sphere r=1 at (0,0,8), identity rotation: build the cold
    // row + prep the way buildTable does (k = 1/a^2 etc.)
    const cl = mosaic.ColdRow{
        .qx = 0, .qy = 0, .qz = 0, .qw = 1,
        .k0 = 1.0, .k1 = 1.0, .k2 = 1.0, .k3 = 0,
        .z0 = -1.0, .z1 = 1.0, .kind = .ellipsoid, .rgba = 0xFFFFFFFF,
    };
    var p = mosaic.Prep{
        .ocx = 0, .ocy = 0, .ocz = -8, .oc2 = 64, .rb2 = 1,
        .t_base = 7, .ident = 1,
        .lx = 0, .ly = 0, .lz = -8,
        .r0x = 1, .r0y = 0, .r0z = 0,
        .r1x = 0, .r1y = 1, .r1z = 0,
        .r2x = 0, .r2y = 0, .r2z = 1,
    };
    // center ray (u=0, v=0): distance to surface along the view ~ 7 -> interior
    const e_center = edgeDistance(&cl, &p, 0.0, 0.0);
    try std.testing.expect(e_center > 1.0);
    // a rim ray: u such that the ray grazes r=1 at depth 8: u = 1/8
    const e_rim = edgeDistance(&cl, &p, 1.0 / 8.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), e_rim, 0.05);
    // just inside: e small positive; just outside: e small negative
    const e_in = edgeDistance(&cl, &p, 1.0 / 8.0 - 0.004, 0.0);
    const e_out = edgeDistance(&cl, &p, 1.0 / 8.0 + 0.004, 0.0);
    try std.testing.expect(e_in > 0.0 and e_in < 0.2);
    try std.testing.expect(e_out < 0.0 and e_out > -0.2);
    p.ident = 0; // unreachable branch usage guard (field must exist)
}
