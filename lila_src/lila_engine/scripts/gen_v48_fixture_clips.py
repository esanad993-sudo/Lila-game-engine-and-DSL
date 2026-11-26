#!/usr/bin/env python3
"""gen_v48_fixture_clips.py — the v48 clips-door rig fixture generator.

THE RUNG (the named follow-up after v47's skinned door): the rig's
ANIMATION CLIPS land in the cartridge — node rest TRS + parent chain
(the chassis) and per-clip shared keyframe grids + TRS tracks, posed by
the STANDING v12 vocabulary plus the f32 software ops (authored nlerp).
This script authors ONE clip-bearing skinned rig in TWO container forms
whose decode is byte-identical:

  clip_walk.gltf  the glTF door — JSON + embedded data-URI buffer
  clip_walk.glb   the glTF door, binary container — JSON chunk + BIN chunk

GEOMETRY: the SAME v47 banner strip (6 verts / 4 tris; verts 0,1 rigid
joint 0, verts 2,3 the 50/50 BLEND pair, verts 4,5 rigid joint 1 — every
coordinate an EVEN integer, exact at f32/f64 and in the Q24.8 algebra).

THE CHASSIS: j1 is j0's CHILD (node 0 children [1]) — the fixture proves
the parent-chain walk, not just a flat rig. Rest TRS:
  j0: translation (-2, 0, 0)          G0 = T(-2,0,0)
  j1: translation ( 4, 4, 0)           G1 = G0 * T(4,4,0) = T(2,4,0)
  IBM0 = inv(G0) = T(2,0,0)      IBM1 = inv(G1) = T(-2,-4,0)
All translations are integers -> exact f32, exact Q24.8 cells, and at
keyframe 0 (t=0: identity rotations, rest translations) the posed verts
equal the bind EXACTLY — the probe's frame-1 check is hand-trivial.

THE CLIPS (two, so the multi-clip landing is proven):
  c0 "swing" — grid [0, 1, 2] s. j0 ROTATION 0 -> 90 -> 180 degrees
    about Y: (0,0,0,1), (0,s45,0,s45), (0,1,0,0) — key 2 is EXACT unit
    cells (0,256,0,0), key 1 rides the Q24.8 grid (181,181). j0
    TRANSLATION (-2,0,0) -> (-2,0,0) -> (-6,0,0) — the last span lerps
    translation WHILE the rotation holds. j1 carries the CONSTANT track
    (its rest rows repeated — the no-channel class).
  c1 "shift" — j1's OWN 2-key grid [0, 2] s, translation (4,4,0) ->
    (12,4,0). The cart plays c0 only; c1's baked cells are the runtime
    probe's landing proof (a per-clip grid must be independent).

THE CART: clip_walk.lila — the committed reference for LANGUAGE.md's v48
authoring recipe: the span search + HOLD past the last key, translation
interp in pure fixed algebra, rotation interp as NLERP through the f32
software ops with the MANDATORY normalize before m4qt (LILA has no slerp
opcode; an un-normalized lerp of two unit quats shrinks the pose by up
to 1-cos(theta/4)), the parents-first chain walk (M_j = M_par[j] * L_j),
then the v47 blend unchanged. Zero engine bytes, zero host bytes.

REGEN CHECK: `--check` regenerates to a temp dir and cmp's against the
committed copies (the v44..v47 discipline: the committed fixture must be
regenerable byte-exact).
"""

import argparse
import base64
import json
import os
import struct
import sys

# ---- the shared geometry (the v47 banner strip, unchanged) ----
VERTS = [
    (-4, 0, 0),  # v0 rigid joint 0
    (-4, 4, 0),  # v1 rigid joint 0
    (0, 0, 0),   # v2 the blend pair
    (0, 4, 0),   # v3 the blend pair
    (4, 0, 0),   # v4 rigid joint 1
    (4, 4, 0),   # v5 rigid joint 1
]
TRIS = [
    (0, 1, 2),
    (1, 3, 2),
    (2, 3, 4),
    (3, 5, 4),
]
JOINTS_PER_VERT = [
    (0, 0, 0, 0),  # v0
    (0, 0, 0, 0),  # v1
    (0, 1, 0, 0),  # v2 the blend pair
    (0, 1, 0, 0),  # v3
    (1, 1, 1, 1),  # v4 padded slots repeat the id
    (1, 1, 1, 1),  # v5
]
WEIGHTS_PER_VERT = [
    (1.0, 0.0, 0.0, 0.0),   # v0
    (1.0, 0.0, 0.0, 0.0),   # v1
    (0.5, 0.5, 0.0, 0.0),   # v2
    (0.5, 0.5, 0.0, 0.0),   # v3
    (1.0, 0.0, 0.0, 0.0),   # v4
    (1.0, 0.0, 0.0, 0.0),   # v5
]

# ---- the chassis (node rest TRS + hierarchy) ----
# j0: T(-2,0,0); j1 (child of j0): T(4,4,0) -> G1 = T(2,4,0)
NODE0_TR = (-2.0, 0.0, 0.0)
NODE1_TR = (4.0, 4.0, 0.0)
IBM0 = (1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2.0, 0, 0, 1)      # inv(T(-2,0,0))
IBM1 = (1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -2.0, -4.0, 0, 1)  # inv(T(2,4,0))

S45 = 0.7071067811865476  # sin(45 deg) — the f32 lands 0.70710677 -> 181 cells

# ---- the clips ----
C0_TIMES = (0.0, 1.0, 2.0)
C0_ROT = [
    (0.0, 0.0, 0.0, 1.0),        # 0 deg   (exact unit cells)
    (0.0, S45, 0.0, S45),        # 90 deg  (rides the Q24.8 grid: 181, 181)
    (0.0, 1.0, 0.0, 0.0),        # 180 deg (exact unit cells: 0,256,0,0)
]
C0_TR = [
    (-2.0, 0.0, 0.0),            # kf0 = j0's rest
    (-2.0, 0.0, 0.0),            # kf1 = unchanged
    (-6.0, 0.0, 0.0),            # kf2 = the walked pose
]
C1_TIMES = (0.0, 2.0)
C1_TR = [
    (4.0, 4.0, 0.0),             # kf0 = j1's rest
    (12.0, 4.0, 0.0),            # kf1 = the shift
]


def payload():
    """The buffer, glTF byte order: f32 positions + u16 indices + u8
    JOINTS_0 + f32 WEIGHTS_0 + f32 IBMs + the clip data (c0 grid/rot/tr,
    c1 grid/tr)."""
    blob = b"".join(struct.pack("<3f", *v) for v in VERTS)
    blob += b"".join(struct.pack("<3H", *t) for t in TRIS)
    blob += b"".join(bytes(r) for r in JOINTS_PER_VERT)
    blob += b"".join(struct.pack("<4f", *w) for w in WEIGHTS_PER_VERT)
    blob += struct.pack("<16f", *IBM0) + struct.pack("<16f", *IBM1)
    blob += b"".join(struct.pack("<f", t) for t in C0_TIMES)
    blob += b"".join(struct.pack("<4f", *r) for r in C0_ROT)
    blob += b"".join(struct.pack("<3f", *t) for t in C0_TR)
    blob += b"".join(struct.pack("<f", t) for t in C1_TIMES)
    blob += b"".join(struct.pack("<3f", *t) for t in C1_TR)
    return blob


def doc_json(blob, embedded):
    """The .gltf JSON (embedded data-URI buffer) or the GLB JSON chunk
    (buffer 0, no uri)."""
    offs = []
    o = 0
    for n in (72, 24, 24, 96, 128, 12, 48, 36, 8, 24):
        offs.append(o)
        o += n
    views = [
        {"buffer": 0, "byteOffset": offs[i], "byteLength": n}
        for i, n in enumerate((72, 24, 24, 96, 128, 12, 48, 36, 8, 24))
    ]
    accessors = [
        {"bufferView": 0, "componentType": 5126, "count": 6, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5123, "count": 12, "type": "SCALAR"},
        {"bufferView": 2, "componentType": 5121, "count": 6, "type": "VEC4"},
        {"bufferView": 3, "componentType": 5126, "count": 6, "type": "VEC4"},
        {"bufferView": 4, "componentType": 5126, "count": 2, "type": "MAT4"},
        {"bufferView": 5, "componentType": 5126, "count": 3, "type": "SCALAR"},
        {"bufferView": 6, "componentType": 5126, "count": 3, "type": "VEC4"},
        {"bufferView": 7, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 8, "componentType": 5126, "count": 2, "type": "SCALAR"},
        {"bufferView": 9, "componentType": 5126, "count": 2, "type": "VEC3"},
    ]
    doc = {
        "asset": {"version": "2.0"},
        "nodes": [
            {"translation": list(NODE0_TR), "children": [1]},
            {"translation": list(NODE1_TR)},
        ],
        "skins": [
            {"joints": [0, 1], "skeleton": 0, "inverseBindMatrices": 4}
        ],
        "animations": [
            {
                "name": "swing",
                "channels": [
                    {"sampler": 0, "target": {"node": 0, "path": "rotation"}},
                    {"sampler": 1, "target": {"node": 0, "path": "translation"}},
                ],
                "samplers": [
                    {"input": 5, "output": 6},
                    {"input": 5, "output": 7},
                ],
            },
            {
                "name": "shift",
                "channels": [
                    {"sampler": 0, "target": {"node": 1, "path": "translation"}}
                ],
                "samplers": [{"input": 8, "output": 9}],
            },
        ],
        "buffers": [{"byteLength": len(blob)}],
        "bufferViews": views,
        "accessors": accessors,
        "meshes": [
            {
                "name": "ClipWalk",
                "skin": 0,
                "primitives": [
                    {
                        "mode": 4,
                        "attributes": {"POSITION": 0, "JOINTS_0": 2, "WEIGHTS_0": 3},
                        "indices": 1,
                    }
                ],
            }
        ],
    }
    if embedded:
        doc["buffers"][0]["uri"] = (
            "data:application/octet-stream;base64,"
            + base64.b64encode(blob).decode()
        )
    return json.dumps(doc, indent=1) + "\n"


CART = r"""// clip_walk.lila — the v48 clips-door demo cart (the named follow-up
// after v47: the rig landed, and now its clips land too — keyframe grids
// + TRS tracks as baked cartridge arrays, posed by the STANDING v12
// vocabulary plus the f32 software ops, zero engine bytes, zero host
// bytes).
//
// THE CHASSIS: rig_par / rig_rtr / rig_rqt (parents-first slots — the
// chain walk is one plain forward loop). THE CLIPS: rig_c0_t/_tr/_rq
// ("swing": 3 keys 0..2 s — j0 rotates 0->90->180 about Y and walks
// -2->-6; j1 carries the CONSTANT track) and rig_c1_t/_tr/_rq ("shift":
// j1's own 2-key grid — this cart plays c0; c1's baked cells are the
// runtime probe's proof).
//
// THE AUTHORING LAWS (the recipe LANGUAGE.md documents):
//   1. POSE FROM THE BIND COPY (the v34/v47 doctrine — never the live array)
//   2. TRANSLATIONS INTERP IN PURE FIXED ALGEBRA (alpha = a fixed div of
//      the grid cells; the lerp is a fixed mul + add)
//   3. ROTATIONS INTERP AS NLERP THROUGH THE f32 OPS — LILA has no slerp
//      opcode; the lerped quat MUST be normalized before m4qt (which
//      assumes a unit quat — an un-normalized lerp of two unit quats
//      shrinks the pose by up to 1-cos(theta/4))
//   4. HOLD PAST THE LAST KEY (the span search stops at nk-2; alpha = 1)
mesh rig from "clip_walk.glb";

game { title: "v48 CLIP WALK"  width: 512  height: 512 }

global {
  arr fixed[4] wq     // the nlerped quat (unit — m4qt assumes unit input)
  arr fixed[16] lm    // the joint-local matrix L_j = T*R
  arr fixed[34] wm    // the world pose matrices (2 joints x 16; the last
                      // two cells pad the probe's capacity lookup)
  arr fixed[20] sk    // scratch: S_j = M_j * IBM_j
  arr fixed[5] s0     // scratch: one skinned influence (skinv target)
  arr fixed[30] bind  // the bind-pose COPY (18 used; the padded cap keeps
                      // the probe's capacity lookup unambiguous)
  tick: u = 0
}

fn init() {
  let i = 0;
  while (i < 18) {
    bind[i] = rig[i];
    i += 1;
  }
}

fn update() {
  cam3(0.0, -20.0, 4.0, 0, 0);
  // the clip clock: t = tick * 0.25 s (64 cells/frame = 4 frames per key)
  let t = tick * 0.25;
  // the SPAN SEARCH (nk = 3, read off the build report): k stops at
  // nk-2 so rows k and k+1 always exist; past the last key the pose HOLDS
  let k = 0;
  while (k < 1 && t >= rig_c0_t[k + 1]) { k += 1; }
  let al = 1.0;
  if (t < rig_c0_t[2]) {
    al = (t - rig_c0_t[k]) / (rig_c0_t[k + 1] - rig_c0_t[k]);
  }
  // THE POSE LOOP — the parents-first chain walk: par[j] < j always
  let j = 0;
  while (j < 2) {
    let tb = (k * 2 + j) * 3;        // the translation row (keyframe-major)
    let tb2 = tb + 6;                // the k+1 row
    let tx = rig_c0_tr[tb] + (rig_c0_tr[tb2] - rig_c0_tr[tb]) * al;
    let ty = rig_c0_tr[tb + 1] + (rig_c0_tr[tb2 + 1] - rig_c0_tr[tb + 1]) * al;
    let tz = rig_c0_tr[tb + 2] + (rig_c0_tr[tb2 + 2] - rig_c0_tr[tb + 2]) * al;
    // THE QUAT NLERP (law 3) — in its own fn: the engine frame holds 32
    // local slots, and the nlerp chain alone costs 14; "split the fn"
    // is the compiler's own advice
    let qb = (k * 2 + j) * 4;
    call clip_nlerp(qb, qb + 8, al); // wq <- the normalized lerped quat
    // L_j = T(lerped) * R(nlerped) — ONE op; then the chain (the slots
    // are parents-first, so M_par is already posed)
    m4qt(lm, 0, wq, 0, tx, ty, tz);
    let p = int(rig_par[j]);
    if (p >= 0) {
      m4mul(wm, j * 16, wm, p * 16, lm, 0);
    } else {
      let i = 0;
      while (i < 16) { wm[j * 16 + i] = lm[i]; i += 1; }
    }
    j += 1;
  }
  // THE BLEND LOOP — the v47 recipe unchanged, over the bind copy
  let v = 0;
  while (v < 6) {
    let accx = 0.0;
    let accy = 0.0;
    let accz = 0.0;
    let i = 0;
    while (i < 4) {
      let wt = rig_jw[v * 8 + 4 + i];
      if (wt > 0) {
        let jj = int(rig_jw[v * 8 + i]);
        m4mul(sk, 0, wm, jj * 16, rig_ibm, jj * 16);
        skinv(s0, 0, sk, 0, bind[v * 3], bind[v * 3 + 1], bind[v * 3 + 2]);
        accx += wt * s0[0];
        accy += wt * s0[1];
        accz += wt * s0[2];
      }
      i += 1;
    }
    rig[v * 3] = accx;
    rig[v * 3 + 1] = accy;
    rig[v * 3 + 2] = accz;
    v += 1;
  }
  tick += 1;
}

// clip_nlerp — law 3: rotation keyframes interp as NLERP through the f32
// software ops (LILA has no slerp opcode). The lerped quat is NORMALIZED
// before m4qt consumes it: an un-normalized lerp of two unit quats shrinks
// the pose by up to 1-cos(theta/4). wq <- the unit Q24.8 quat cells.
// (params are `fixed` — the only value param width the language carries;
// the row offsets are whole cells, so int() recovers them exactly)
fn clip_nlerp(qb: fixed, qb2: fixed, al: fixed) {
  let q0 = int(qb);
  let q1 = int(qb2);
  let a = f32(al);
  let x0 = f32(rig_c0_rq[q0]);      let x1 = f32(rig_c0_rq[q1]);
  let y0 = f32(rig_c0_rq[q0 + 1]);  let y1 = f32(rig_c0_rq[q1 + 1]);
  let z0 = f32(rig_c0_rq[q0 + 2]);  let z1 = f32(rig_c0_rq[q1 + 2]);
  let w0 = f32(rig_c0_rq[q0 + 3]);  let w1 = f32(rig_c0_rq[q1 + 3]);
  let nx = x0 * (1.0f - a) + x1 * a;
  let ny = y0 * (1.0f - a) + y1 * a;
  let nz = z0 * (1.0f - a) + z1 * a;
  let nw = w0 * (1.0f - a) + w1 * a;
  let d = nx * nx + ny * ny + nz * nz + nw * nw;
  let inv = 1.0f / fsqrt(d);
  wq[0] = fixed(nx * inv);
  wq[1] = fixed(ny * inv);
  wq[2] = fixed(nz * inv);
  wq[3] = fixed(nw * inv);
}

fn draw() {
  draw3di(rig, 6, rig_idx, 12, 0.0, 0.0, 0.0, 0, 0x66CCFFD0);
}
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_clips)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "demo", "forge_clips")

    if args.check:
        import tempfile
        import filecmp
        with tempfile.TemporaryDirectory() as td:
            blob = payload()
            with open(os.path.join(td, "clip_walk.gltf"), "w") as f:
                f.write(doc_json(blob, embedded=True))
            json_bytes = doc_json(blob, embedded=False).encode()
            while len(json_bytes) % 4 != 0:
                json_bytes += b" "
            glb = b"glTF" + struct.pack("<II", 2, 0)
            glb += struct.pack("<II", len(json_bytes), 0x4E4F534A)
            glb += json_bytes
            glb += struct.pack("<II", len(blob), 0x004E4942)
            glb += blob
            glb = bytearray(glb)
            glb[8:12] = struct.pack("<I", len(glb))
            with open(os.path.join(td, "clip_walk.glb"), "wb") as f:
                f.write(glb)
            with open(os.path.join(td, "clip_walk.lila"), "w") as f:
                f.write(CART)
            ok = True
            for name in ("clip_walk.gltf", "clip_walk.glb", "clip_walk.lila"):
                a = os.path.join(td, name)
                b = os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print(f"REGEN MISMATCH: {name} != committed copy")
                    ok = False
                else:
                    print(f"ok: {name} regenerates byte-exact")
            sys.exit(0 if ok else 1)

    os.makedirs(out, exist_ok=True)
    blob = payload()
    with open(os.path.join(out, "clip_walk.gltf"), "w") as f:
        f.write(doc_json(blob, embedded=True))
    json_bytes = doc_json(blob, embedded=False).encode()
    while len(json_bytes) % 4 != 0:
        json_bytes += b" "
    glb = b"glTF" + struct.pack("<II", 2, 0)
    glb += struct.pack("<II", len(json_bytes), 0x4E4F534A)
    glb += json_bytes
    glb += struct.pack("<II", len(blob), 0x004E4942)
    glb += blob
    glb = bytearray(glb)
    glb[8:12] = struct.pack("<I", len(glb))
    with open(os.path.join(out, "clip_walk.glb"), "wb") as f:
        f.write(glb)
    with open(os.path.join(out, "clip_walk.lila"), "w") as f:
        f.write(CART)
    print(f"wrote clip_walk.gltf / clip_walk.glb / clip_walk.lila -> {out}")


if __name__ == "__main__":
    main()
