#!/usr/bin/env python3
"""gen_v57_fixture_morph.py — the v57 morph-door fixture generator.

THE RUNG: morph targets (the long-named consumer-surface follow-up since
v46/v47/v48) — the glTF door accepts `targets` + `weights`, and the
landing is the CARTRIDGE (the v47/v48 doctrine): per-target POSITION
delta arrays + the ONE initial-weight row, consumed by the standing
fixed-blend idiom (pos += w * delta — a Q0.8 fixed mul, zero engine
bytes). This script authors ONE static morph mesh in TWO container forms
whose decode is byte-identical:

  banner.gltf  the glTF door — JSON + embedded data-URI buffer
  banner.glb   the glTF door, binary container — JSON chunk + BIN chunk

GEOMETRY: the 6-vert / 4-tri banner strip (the v47 shape, no skin) with
TWO morph targets — a "left" shape and a "right" shape:
  * target 0 moves verts 0..3 +8 x  (the left half + the middle)
  * target 1 moves verts 2..5 +8 x  (the right half + the middle)
  * the middle column (verts 2,3) rides BOTH targets — the two-target
    blend class; at ANY weight pair summing to the mw row its
    displacement is INVARIANT (8*(w0+w1) cells), so the center stays
    pinned while the ends swing opposite — the demo's whole point.
All coordinates are EVEN integers — exactly representable in f32/f64 at
both parse paths. The deltas land at Q24.8 (the cart claims scale 256.0):
8 units = 2048 cells = 2^11, so (w * 2048) >> 8 is EXACT for every
integer weight cell — no rounding luck anywhere in the chain.

THE WEIGHTS: mesh-level `weights: [0.25, 0.5]` — the mw row lands
Q0.8-of-256 as [64, 128] (round(w*256), unclamped).

THE CART: morph_blend.lila — the committed demo that consumes the
fixture end-to-end: init() freezes the bind copy and seeds the live
weight cells FROM the landed mw row (frame 1 IS the mw-driven blend);
update() re-blends every vertex from the bind copy (pos = bind + w0*m0 +
w1*m1, the documented recipe) and animates the weights on a 9-phase
cycle (the game owns the weight cells; the landed row is the INITIAL
state). Hand-derived cells:
  phase p (frame F = p+1, p = (F-1) % 9):  w0 = 64+16p, w1 = 128-16p
    v0/v1.x = -512 + 128p     v2/v3.x = 1536 (invariant)
    v4/v5.x = 2048 - 128p     y/z never move.

REGEN CHECK: `--check` regenerates to a temp dir and cmp's against the
committed copies (the v44-v47 discipline: the committed fixture must be
regenerable byte-exact).
"""

import argparse
import base64
import json
import os
import struct
import sys

# verts: (x, y, z) — the banner strip (the v47 shape, unskinned)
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


def payload():
    """The buffer: f32 LE positions + f32 LE normals + u16 LE indices +
    f32 LE target-0 deltas + f32 LE target-1 deltas (glTF byte order)."""
    blob = b"".join(struct.pack("<3f", *v) for v in VERTS)
    blob += b"".join(struct.pack("<3f", *NORMAL) for _ in VERTS)
    blob += b"".join(struct.pack("<3H", *t) for t in TRIS)
    blob += b"".join(struct.pack("<3f", *d) for d in DELTA0)
    blob += b"".join(struct.pack("<3f", *d) for d in DELTA1)
    return blob


def gltf_json(embedded: bool) -> str:
    pos_bytes = len(VERTS) * 12            # 72
    nrm_bytes = len(VERTS) * 12            # 72
    idx_bytes = len(TRIS) * 3 * 2          # 24
    d0_bytes = len(VERTS) * 12             # 72
    d1_bytes = len(VERTS) * 12             # 72
    offs = [0]
    for n in (pos_bytes, nrm_bytes, idx_bytes, d0_bytes, d1_bytes):
        offs.append(offs[-1] + n)
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v57_fixture_morph.py"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": "Banner"}],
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


CART = """// morph_blend.lila — the v57 morph-door demo cart (the long-named
// consumer-surface follow-up since v46/v47/v48: morph targets landed, and
// the runtime consumer is the CARTRIDGE — the standing fixed-blend
// idiom, zero engine bytes).
//
// The mesh lands as the INDEXED form (mq / mq_idx / mq_m0 / mq_m1 /
// mq_mw): base verts + per-target POSITION delta arrays + the ONE
// initial-weight row (Q0.8-of-256, [64, 128] here). The recipe is the
// v47 blend minus the rig:
//   pos = bind + w0 * m0 + w1 * m1     (fixed mul256 renorms each term)
// init() freezes the bind copy; update() derives THIS frame's weights
// from tick (frame 1 = the LANDED mw row — the landing proof), blends
// every vertex from the bind copy, then advances tick (the v47
// consume-then-advance discipline). The weights animate on a 9-phase
// cycle (the game owns the weight cells; the landed row is the INITIAL
// state; the per-phase step derives from the mw row itself — a fixed
// div, exact). The deltas land as 2048 cells (8 units at scale 256.0 =
// Q24.8, 2^11), so every integer weight cell blends EXACT:
//   phase p: w0 = 64+16p, w1 = 128-16p
//     v0/v1.x = -512 + 128p    v2/v3.x = 1536 (INVARIANT — the pinned
//                              middle rides both targets at a constant
//                              sum)    v4/v5.x = 2048 - 128p
mesh mq from "banner.glb" scale 256.0;

game { title: "v57 MORPH BLEND"  width: 512  height: 512 }

global {
  arr fixed[18] bind   // the base-pose COPY (the v34/v47 doctrine: blend
                       // from the copy, never from the live array — a
                       // blend read from the mutated verts would
                       // accumulate every frame)
  arr fixed[2] w       // the LIVE weight cells (frame 1 = the landed mw row)
  arr fixed[2] wstep   // the per-phase weight step, derived ONCE from the
                       // landed row (mw/4 and mw/8 both = 16 cells here —
                       // exact fixed divs; 0.0625 is NOT writable as a
                       // literal, Q24.8 fixed literals cap at 2 decimals)
  tick: u = 0
}

fn init() {
  let i = 0;
  while (i < 18) {
    bind[i] = mq[i];
    i += 1;
  }
  w[0] = mq_mw[0];
  w[1] = mq_mw[1];
  wstep[0] = mq_mw[0] / 4.0;   // 64/4 = 16 cells — exact
  wstep[1] = mq_mw[1] / 8.0;   // 128/8 = 16 cells — exact
}

fn update() {
  cam3(0.0, -20.0, 4.0, 0, 0);
  // THE WEIGHTS FOR THIS FRAME — phase p = tick % 9, so frame 1 (tick 0)
  // blends with the LANDED mw row exactly (the landing proof), and frame
  // F blends with p = (F-1) % 9. Consume-then-advance: the v47 doctrine
  // (pose with the current tick, tick AFTER).
  let p = tick % 9;
  w[0] = mq_mw[0] + p * wstep[0];
  w[1] = mq_mw[1] - p * wstep[1];
  // THE MORPH BLEND — the v57 recipe over every vertex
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
  draw3di(mq, 6, mq_idx, 12, 0.0, 0.0, 0.0, 0, 0xCC66FFD0);
}
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_morph)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "demo", "forge_morph")

    if args.check:
        import tempfile
        import filecmp
        with tempfile.TemporaryDirectory() as td:
            write_gltf(os.path.join(td, "banner.gltf"))
            write_glb(os.path.join(td, "banner.glb"))
            with open(os.path.join(td, "morph_blend.lila"), "w") as f:
                f.write(CART)
            ok = True
            for name in ("banner.gltf", "banner.glb", "morph_blend.lila"):
                a = os.path.join(td, name)
                b = os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print(f"REGEN MISMATCH: {name} != committed copy")
                    ok = False
                else:
                    print(f"ok: {name} regenerates byte-exact")
            sys.exit(0 if ok else 1)

    os.makedirs(out, exist_ok=True)
    write_gltf(os.path.join(out, "banner.gltf"))
    write_glb(os.path.join(out, "banner.glb"))
    with open(os.path.join(out, "morph_blend.lila"), "w") as f:
        f.write(CART)
    print(f"wrote banner.gltf / banner.glb / morph_blend.lila -> {out}")


if __name__ == "__main__":
    main()
