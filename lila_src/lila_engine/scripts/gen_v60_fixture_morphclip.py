#!/usr/bin/env python3
"""gen_v60_fixture_morphclip.py — the v60 weights-channel fixture generator.

THE RUNG: the morph weights ANIMATION channel (the weights-channel door,
v57's named follow-up) — a glTF animation channel with target.path
'weights' lands as the clip's morph weight track, in BOTH cartridge doors
the morph landing serves: the rig form (skinned+morph, the clip arrays
grow <name>_c<i>_mw beside the tr/rq tracks) and the STATIC form (the
indexed morph landing grows the clip arrays — the canonical blend-shape
shape). Zero engine bytes, zero host bytes, zero wire changes: the track
is GARR cells, consumed by the AUTHORED RECIPE (the clips recipe's
translation law — a pure fixed lerp — applied to the weight cells, then
the v57 blend idiom). This script authors the STATIC form in TWO
container forms whose decode is byte-identical:

  wobble.gltf  the glTF door — JSON + embedded data-URI buffer
  wobble.glb   the glTF door, binary container — JSON chunk + BIN chunk

GEOMETRY: the v57 banner shape verbatim (6 verts / 4 tris, TWO targets —
the middle column rides both; all coordinates even integers, the deltas
8 units = 2048 cells = 2^11 so every integer weight cell blends EXACT).

THE WEIGHTS: mesh-level `weights: [0.25, 0.5]` — the static mw row lands
Q0.8-of-256 as [64, 128] (the INITIAL state, the v57 law — untouched by
the clip).

THE CLIP ("bloom"): THREE keys at t = 0 / 1 / 2 s, the weight rows
  k0 [0.25, 0.50]  == the mesh's rest weights — THE DISCIPLINED EXPORT
                     (frame 1 blends identically to the mw row: the
                     initial-state law stays provable with the clip live)
  k1 [0.50, 0.25]
  k2 [0.75, 0.00]
Every weight is dyadic (64/128/192 cells — exact in Q0.8), and every
key's weight SUM is 192 cells — the middle column's displacement is
INVARIANT at 8*192 = 1536 cells through ANY linear interp of the pair
(the v57 invariant class, now proven through the clip's own track).

THE CART: morphclip.lila — the committed consumer. The clock t = tick *
0.25 s (4 frames per key): every span alpha lands on an exact dyadic
(0, 0.25, 0.5, 0.75, 1), so the fixed lerp on the weight cells is EXACT
at every frame. Hand-derived cells (frame F, tick = F-1):
  F=1  al=0.00 k=0 -> w=[64,128]  (== the mw row: the landing proof)
  F=2  al=0.25     -> w=[80,112]   F=3 al=0.50 -> w=[96,96]
  F=4  al=0.75     -> w=[112,80]   F=5 al=0.00 k=1 -> w=[128,64]
  F=6..8           -> w=[144,48] / [160,32] / [176,16]
  F>=9 t >= 2 s    -> HOLD at k2: w=[192,0] (the hold-past-last-key law)
    v0/v1.x = -1024 + 8*w0    v2/v3.x = 1536 (INVARIANT)
    v4/v5.x = 1024 + 8*w1     y/z never move.

REGEN CHECK: `--check` regenerates to a temp dir and cmp's against the
committed copies (the v44-v59 discipline: the committed fixture must be
regenerable byte-exact).
"""

import argparse
import base64
import json
import os
import struct
import sys

# verts: (x, y, z) — the banner strip (the v57 shape, unskinned)
VERTS = [
    (-4, 0, 0),  # v0 target-0 only
    (-4, 4, 0),  # v1 target-0 only
    (0, 0, 0),   # v2 BOTH targets (the pinned middle)
    (0, 4, 0),   # v3 BOTH targets
    (4, 0, 0),   # v4 target-1 only
    (4, 4, 0),   # v5 target-1 only
]
TRIS = [
    (0, 1, 2),
    (1, 3, 2),
    (2, 3, 4),
    (3, 5, 4),
]
NORMAL = (0.0, 0.0, 1.0)
# per-vertex POSITION deltas, in file units (even integers, exact)
DELTA0 = [(8, 0, 0), (8, 0, 0), (8, 0, 0), (8, 0, 0), (0, 0, 0), (0, 0, 0)]
DELTA1 = [(0, 0, 0), (0, 0, 0), (8, 0, 0), (8, 0, 0), (8, 0, 0), (8, 0, 0)]
WEIGHTS = [0.25, 0.5]  # the mw row: round(w*256) -> [64, 128]

# the clip "bloom": 3 keys, the weight rows keyframe-major
CLIP_NAME = "bloom"
TIMES = [0.0, 1.0, 2.0]
WOUT = [0.25, 0.5, 0.5, 0.25, 0.75, 0.0]  # k0 | k1 | k2 (each == [w0, w1])


def payload():
    """The buffer: f32 LE positions + f32 LE normals + u16 LE indices +
    f32 LE target deltas + f32 LE keyframe times + f32 LE weight track
    (glTF byte order)."""
    blob = b"".join(struct.pack("<3f", *v) for v in VERTS)
    blob += b"".join(struct.pack("<3f", *NORMAL) for _ in VERTS)
    blob += b"".join(struct.pack("<3H", *t) for t in TRIS)
    blob += b"".join(struct.pack("<3f", *d) for d in DELTA0)
    blob += b"".join(struct.pack("<3f", *d) for d in DELTA1)
    blob += b"".join(struct.pack("<f", t) for t in TIMES)
    blob += b"".join(struct.pack("<f", w) for w in WOUT)
    return blob


def gltf_json(embedded: bool) -> str:
    pos_bytes = len(VERTS) * 12            # 72
    nrm_bytes = len(VERTS) * 12            # 72
    idx_bytes = len(TRIS) * 3 * 2           # 24
    d0_bytes = len(VERTS) * 12             # 72
    d1_bytes = len(VERTS) * 12             # 72
    t_bytes = len(TIMES) * 4               # 12
    w_bytes = len(WOUT) * 4                # 24
    offs = [0]
    for n in (pos_bytes, nrm_bytes, idx_bytes, d0_bytes, d1_bytes,
              t_bytes, w_bytes):
        offs.append(offs[-1] + n)
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v60_fixture_morphclip.py"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": "Banner"}],
        "animations": [
            {
                "name": CLIP_NAME,
                "channels": [
                    {"sampler": 0, "target": {"node": 0, "path": "weights"}}
                ],
                "samplers": [{"input": 5, "output": 6}],
            }
        ],
        "buffers": [
            (
                {
                    "byteLength": offs[-1],
                    "uri": "data:application/octet-stream;base64," + b64(payload()),
                }
                if embedded
                else {"byteLength": offs[-1]}
            )
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": offs[0], "byteLength": pos_bytes},
            {"buffer": 0, "byteOffset": offs[1], "byteLength": nrm_bytes},
            {"buffer": 0, "byteOffset": offs[2], "byteLength": idx_bytes},
            {"buffer": 0, "byteOffset": offs[3], "byteLength": d0_bytes},
            {"buffer": 0, "byteOffset": offs[4], "byteLength": d1_bytes},
            {"buffer": 0, "byteOffset": offs[5], "byteLength": t_bytes},
            {"buffer": 0, "byteOffset": offs[6], "byteLength": w_bytes},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": len(VERTS),
             "type": "VEC3", "min": [-4, 0, 0], "max": [4, 4, 0]},
            {"bufferView": 1, "componentType": 5126, "count": len(VERTS),
             "type": "VEC3"},
            {"bufferView": 2, "componentType": 5123,
             "count": len(TRIS) * 3, "type": "SCALAR"},
            {"bufferView": 3, "componentType": 5126, "count": len(VERTS),
             "type": "VEC3"},
            {"bufferView": 4, "componentType": 5126, "count": len(VERTS),
             "type": "VEC3"},
            {"bufferView": 5, "componentType": 5126, "count": len(TIMES),
             "type": "SCALAR", "min": [0.0], "max": [2.0]},
            {"bufferView": 6, "componentType": 5126, "count": len(WOUT),
             "type": "SCALAR", "min": [0.0], "max": [0.75]},
        ],
        "meshes": [
            {
                "name": "Banner",
                "weights": WEIGHTS,
                "primitives": [
                    {
                        "mode": 4,
                        "attributes": {"POSITION": 0, "NORMAL": 1},
                        "indices": 2,
                        "targets": [{"POSITION": 3}, {"POSITION": 4}],
                    }
                ],
            }
        ],
    }
    # compact, sorted keys: deterministic bytes
    return json.dumps(doc, separators=(",", ":"), sort_keys=True)


def write_gltf(path):
    with open(path, "w") as f:
        f.write(gltf_json(embedded=True) + "\n")


def write_glb(path):
    js = gltf_json(embedded=False).encode()
    while len(js) % 4 != 0:
        js += b" "
    body = payload()
    # GLB header: magic(4) + version u32(4) + total u32(4) = 12 bytes
    out = b"glTF" + struct.pack("<II", 2, 0)
    out += struct.pack("<II", len(js), 0x4E4F534A) + js
    out += struct.pack("<II", len(body), 0x004E4942) + body
    total = 12 + 8 + len(js) + 8 + len(body)
    out = out[:8] + struct.pack("<I", total) + out[12:]
    with open(path, "wb") as f:
        f.write(out)


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


CART = """// morphclip.lila — the v60 weights-channel demo cart (the named
// follow-up since v57: the morph weights ANIMATION channel landed, and
// the runtime consumer is the CARTRIDGE — the clips recipe's translation
// law applied to the weight cells, zero engine bytes).
//
// The mesh lands as the INDEXED morph form (mq / mq_idx / mq_m0 /
// mq_m1 / mq_mw) PLUS the clip arrays (mq_c0_t / mq_c0_mw): the shared
// keyframe grid at Q24.8 seconds and the morph weight track at
// Q0.8-of-256, keyframe-major ([k][t] = cell k*2+t — 2 targets here).
// The landed mw row stays the INITIAL state (the v57 law); the clip's
// first key IS the rest weights (the disciplined export), so frame 1
// blends identically either way.
//
// THE RECIPE (the v57 blend, weights driven by the clip):
//   1. freeze the bind copy (the v34/v47 doctrine)
//   2. the clip clock t = tick * 0.25 s — 4 frames per key, every span
//      alpha an exact dyadic (0 / 0.25 / 0.5 / 0.75 / 1)
//   3. THE SPAN SEARCH (nk = 3): k stops at nk-2 so rows k and k+1
//      always exist; PAST THE LAST KEY THE WEIGHTS HOLD (al = 1)
//   4. w[t] = mwt[k*2+t] + (mwt[(k+1)*2+t] - mwt[k*2+t]) * al
//      — PURE FIXED ALGEBRA (the clips recipe's translation law; the
//      fixed div for al is exact: 64m/256 = m/4)
//   5. pos = bind + w0 * m0 + w1 * m1 (the v57 Q0.8 idiom verbatim)
//
// Hand-derived cells (frame F, tick = F-1):
//   F=1 al=0    k=0 -> w=[64,128]   (== the landed mw row — the proof)
//   F=2 al=0.25     -> w=[80,112]   F=3 al=0.50 -> w=[96,96]
//   F=4 al=0.75     -> w=[112,80]   F=5 k=1 al=0 -> w=[128,64]
//   F=6..8          -> w=[144,48] / [160,32] / [176,16]
//   F>=9 (t >= 2 s) -> HOLD w=[192,0]
//     v0/v1.x = -1024 + 8*w0    v2/v3.x = 1536 (INVARIANT — every key's
//     weight sum is 192, so the pinned middle never moves through ANY
//     linear interp of the pair)    v4/v5.x = 1024 + 8*w1
mesh mq from "wobble.glb" scale 256.0;

game { title: "v60 MORPH CLIP"  width: 512  height: 512 }

global {
  arr fixed[18] bind   // the base-pose COPY (the v34/v47 doctrine: blend
                       // from the copy, never from the live array)
  arr fixed[2] w       // the LIVE weight cells (frame 1 = the clip's
                       // first key == the landed mw row)
  tick: u = 0
}

fn init() {
  let i = 0;
  while (i < 18) {
    bind[i] = mq[i];
    i += 1;
  }
}

fn update() {
  cam3(0.0, -20.0, 4.0, 0, 0);
  // THE CLIP CLOCK — t in Q24.8 seconds (64 cells/frame = 4 frames/key)
  let t = tick * 0.25;
  // THE SPAN SEARCH (nk = 3, read off the build report): k stops at
  // nk-2 so rows k and k+1 always exist; PAST THE LAST KEY THE
  // WEIGHTS HOLD
  let k = 0;
  while (k < 1 && t >= mq_c0_t[k + 1]) { k += 1; }
  let al = 1.0;
  if (t < mq_c0_t[2]) {
    al = (t - mq_c0_t[k]) / (mq_c0_t[k + 1] - mq_c0_t[k]);
  }
  // THE WEIGHTS FOR THIS FRAME — the clips recipe's TRANSLATION law
  // (pure fixed lerp) on the weight-track cells, keyframe-major
  w[0] = mq_c0_mw[k * 2]     + (mq_c0_mw[k * 2 + 2]     - mq_c0_mw[k * 2]) * al;
  w[1] = mq_c0_mw[k * 2 + 1] + (mq_c0_mw[k * 2 + 3]     - mq_c0_mw[k * 2 + 1]) * al;
  // THE MORPH BLEND — the v57 recipe over every vertex, from the copy
  let v = 0;
  while (v < 6) {
    mq[v * 3]     = bind[v * 3]     + w[0] * mq_m0[v * 3]     + w[1] * mq_m1[v * 3];
    mq[v * 3 + 1] = bind[v * 3 + 1] + w[0] * mq_m0[v * 3 + 1] + w[1] * mq_m1[v * 3 + 1];
    mq[v * 3 + 2] = bind[v * 3 + 2] + w[0] * mq_m0[v * 3 + 2] + w[1] * mq_m1[v * 3 + 2];
    v += 1;
  }
  tick += 1;
}

fn draw() {
  draw3di(mq, 6, mq_idx, 12, 0.0, 0.0, 0.0, 0, 0x66FFCCD0);
}
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_morphclip)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "demo", "forge_morphclip")

    if args.check:
        import tempfile
        import filecmp
        with tempfile.TemporaryDirectory() as td:
            write_gltf(os.path.join(td, "wobble.gltf"))
            write_glb(os.path.join(td, "wobble.glb"))
            with open(os.path.join(td, "morphclip.lila"), "w") as f:
                f.write(CART)
            ok = True
            for name in ("wobble.gltf", "wobble.glb", "morphclip.lila"):
                a = os.path.join(td, name)
                b = os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print(f"REGEN MISMATCH: {name} != committed copy")
                    ok = False
                else:
                    print(f"ok: {name} regenerates byte-exact")
            sys.exit(0 if ok else 1)

    os.makedirs(out, exist_ok=True)
    write_gltf(os.path.join(out, "wobble.gltf"))
    write_glb(os.path.join(out, "wobble.glb"))
    with open(os.path.join(out, "morphclip.lila"), "w") as f:
        f.write(CART)
    print(f"wrote wobble.gltf / wobble.glb / morphclip.lila -> {out}")


if __name__ == "__main__":
    main()
