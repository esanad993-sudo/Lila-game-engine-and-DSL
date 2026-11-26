#!/usr/bin/env python3
"""gen_v47_fixture_skin.py — the v47 skinned-door rig fixture generator.

THE RUNG: the skinned glTF door (P26.2's named follow-up — joints/weights
gain a runtime consumer, and the consumer is the CARTRIDGE: the rig lands
as four global fixed arrays posed by the standing v12 vocabulary). This
script authors ONE skinned rig in TWO container forms whose decode is
byte-identical:

  skin_strip.gltf  the glTF door — JSON + embedded data-URI buffer
  skin_strip.glb   the glTF door, binary container — JSON chunk + BIN chunk

GEOMETRY: a 6-vert / 4-tri "banner strip" across TWO joints — small
enough to review, carrying every rig class the door claims:
  * verts 0,1: rigid, weight 1.0 on joint 0
  * verts 2,3: the 50/50 BLEND pair (the class the v12 skinv could never
    express — the rung's whole point)
  * verts 4,5: rigid, weight 1.0 on joint 1 (padded slots repeat the id,
    exercising the zero-weight-slot-still-valid rule)
All coordinates are EVEN integers — exactly representable in f32 and in
f64 at both parse paths, and the 50/50 blend halves them EXACTLY in the
Q0.8-of-256 integer algebra (no rounding luck anywhere in the chain).

THE RIG: two joints, identity TRS (nodes carry no rotation/translation),
so the inverseBindMatrices are IDENTITY f32 — the demo cart's identity-
quat walk (quat_aa axis anything, angle 0 -> identity; m4qt -> pure
translation; m4mul with identity IBM -> unchanged) makes every posed
cell HAND-DERIVABLE: bind + (w0*dx0 + w1*dx1) with w in Q0.8-of-256.

THE CART: skin_blend.lila — the committed demo that consumes the fixture
end-to-end: the bake loads the four rig arrays, update() walks joint 0 by
16 cells/frame (joint 1 static), the blend loop reads jw, composes
S_j = M_j * IBM_j per active influence (m4mul), applies (skinv into
scratch), and accumulates the Q0.8-weighted sum with plain fixed muls —
the documented v47 authoring recipe, zero engine ops beyond v12's.

REGEN CHECK: `--check` regenerates to a temp dir and cmp's against the
committed copies (the v44/v45/v46 discipline: the committed fixture must
be regenerable byte-exact).
"""

import argparse
import base64
import json
import os
import struct
import sys

# verts: (x, y, z) — the banner strip; y is "up" in the fixture's frame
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
    (0, 1, 0, 0),  # v3 the blend pair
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
IDENTITY16 = (1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0)


def payload():
    """The buffer: f32 LE positions + u16 LE indices + u8 LE JOINTS_0 +
    f32 LE WEIGHTS_0 + f32 LE identity IBMs x2 (glTF byte order)."""
    blob = b"".join(struct.pack("<3f", *v) for v in VERTS)
    blob += b"".join(struct.pack("<3H", *t) for t in TRIS)
    blob += b"".join(bytes(r) for r in JOINTS_PER_VERT)
    blob += b"".join(struct.pack("<4f", *w) for w in WEIGHTS_PER_VERT)
    blob += b"".join(struct.pack("<16f", *IDENTITY16) for _ in range(2))
    return blob


def gltf_json(embedded: bool) -> str:
    pos_bytes = len(VERTS) * 12            # 72
    idx_bytes = len(TRIS) * 3 * 2           # 24
    jnt_bytes = len(VERTS) * 4              # 24
    wgt_bytes = len(VERTS) * 16             # 96
    ibm_bytes = 2 * 64                      # 128
    offs = [0]
    for n in (pos_bytes, idx_bytes, jnt_bytes, wgt_bytes, ibm_bytes):
        offs.append(offs[-1] + n)
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v47_fixture_skin.py"},
        "scene": 0,
        "scenes": [{"nodes": [2]}],
        "nodes": [{"name": "j0"}, {"name": "j1"}, {"mesh": 0, "name": "Strip"}],
        "skins": [
            {"joints": [0, 1], "skeleton": 0, "inverseBindMatrices": 4}
        ],
        "buffers": [
            (
                {
                    "byteLength": offs[-1],
                    "uri": "data:application/octet-stream;base64"
                    + ("" if False else "") + ":" + b64(payload()),
                }
                if embedded
                else {"byteLength": offs[-1]}
            )
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": offs[0], "byteLength": pos_bytes},
            {"buffer": 0, "byteOffset": offs[1], "byteLength": idx_bytes},
            {"buffer": 0, "byteOffset": offs[2], "byteLength": jnt_bytes},
            {"buffer": 0, "byteOffset": offs[3], "byteLength": wgt_bytes},
            {"buffer": 0, "byteOffset": offs[4], "byteLength": ibm_bytes},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": len(VERTS),
             "type": "VEC3", "min": [-4, 0, 0], "max": [4, 4, 0]},
            {"bufferView": 1, "componentType": 5123,
             "count": len(TRIS) * 3, "type": "SCALAR"},
            {"bufferView": 2, "componentType": 5121, "count": len(VERTS),
             "type": "VEC4"},
            {"bufferView": 3, "componentType": 5126, "count": len(VERTS),
             "type": "VEC4"},
            {"bufferView": 4, "componentType": 5126, "count": 2,
             "type": "MAT4"},
        ],
        "meshes": [
            {
                "name": "Strip",
                "skin": 0,
                "primitives": [
                    {
                        "mode": 4,
                        "attributes": {
                            "POSITION": 0, "JOINTS_0": 2, "WEIGHTS_0": 3
                        },
                        "indices": 1,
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


CART = """// skin_blend.lila — the v47 skinned-door demo cart (P26.2's named
// follow-up: joints/weights landed, and the runtime consumer is the
// CARTRIDGE — the standing v12 rig vocabulary, zero engine bytes).
//
// The rig lands as four baked global arrays (strip / strip_idx /
// strip_jw / strip_ibm). update() walks joint 0 by 64 cells/frame with a
// zero-axis identity quat (the v34 probe idiom: m4qt is a pure
// translation, m4mul with the identity IBM changes nothing), applies
// every active influence through S_j = M_j * IBM_j (m4mul + skinv into
// scratch), and accumulates the Q0.8-of-256 weighted blend with plain
// fixed muls — the documented v47 authoring recipe:
//   verts 0,1 (w=256 on j0): move +tick*64 cells   (exact addition)
//   verts 2,3 (w=128+128):   move +tick*32 cells   (the BLEND class)
//   verts 4,5 (w=256 on j1): stay                  (the control)
mesh strip from "skin_strip.glb";

game { title: "v47 SKIN BLEND"  width: 512  height: 512 }

global {
  arr fixed[4] lq     // the identity quat (zero axis — the v34 idiom)
  arr fixed[32] wm    // per-joint pose matrices (2 joints x 16, column-major)
  arr fixed[16] sk    // scratch: S_j = M_j * IBM_j
  arr fixed[3] s0     // scratch: one skinned influence (skinv target)
  arr fixed[18] bind  // the bind-pose COPY (the v34 doctrine: pose from
                      // the copy, never from the live array — a pose read
                      // from the mutated verts would accumulate every
                      // frame: the runtime cell probe caught exactly that
                      // on this cart's first build)
  tick: u = 0
}

fn init() {
  // freeze the landed bind pose once: skinv reads `bind`, the blend
  // writes `strip` — the rig re-poses from scratch every frame
  let i = 0;
  while (i < 18) {
    bind[i] = strip[i];
    i += 1;
  }
}

fn update() {
  cam3(0.0, -20.0, 4.0, 0, 0);
  // joint 0 walks +64 cells/frame (tx = tick * 0.25, all cells exact);
  // joint 1 stays. Pose FIRST (frame 1 = the bind pose, tick=0), tick AFTER.
  quat_aa(lq, 0, 0.0, 0.0, 0.0, 0);            // zero axis -> exact identity
  m4qt(wm, 0, lq, 0, tick * 0.25, 0.0, 0.0);   // joint 0: pure translation
  quat_aa(lq, 0, 0.0, 0.0, 0.0, 0);            // identity again
  m4qt(wm, 16, lq, 0, 0.0, 0.0, 0.0);          // joint 1: identity (static)
  // THE BLEND LOOP — the v47 recipe over every unique vertex
  let v = 0;
  while (v < 6) {
    let accx = 0.0;   // fixed accumulators — the blend terms are fixed muls
    let accy = 0.0;
    let accz = 0.0;
    let i = 0;
    while (i < 4) {
      let wt = strip_jw[v * 8 + 4 + i];
      if (wt > 0) {
        // int() truncates the fixed cell to the joint's row offset (ints
        // are the m4 offset convention; weights stay fixed for the blend)
        let j = int(strip_jw[v * 8 + i]);
        m4mul(sk, 0, wm, j * 16, strip_ibm, j * 16);
        skinv(s0, 0, sk, 0, bind[v * 3], bind[v * 3 + 1], bind[v * 3 + 2]);
        accx += wt * s0[0];
        accy += wt * s0[1];
        accz += wt * s0[2];
      }
      i += 1;
    }
    strip[v * 3] = accx;
    strip[v * 3 + 1] = accy;
    strip[v * 3 + 2] = accz;
    v += 1;
  }
  tick += 1;
}

fn draw() {
  draw3di(strip, 6, strip_idx, 12, 0.0, 0.0, 0.0, 0, 0x66CCFFD0);
}
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_skin)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "demo", "forge_skin")

    if args.check:
        import tempfile
        import filecmp
        with tempfile.TemporaryDirectory() as td:
            write_gltf(os.path.join(td, "skin_strip.gltf"))
            write_glb(os.path.join(td, "skin_strip.glb"))
            with open(os.path.join(td, "skin_blend.lila"), "w") as f:
                f.write(CART)
            ok = True
            for name in ("skin_strip.gltf", "skin_strip.glb", "skin_blend.lila"):
                a = os.path.join(td, name)
                b = os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print(f"REGEN MISMATCH: {name} != committed copy")
                    ok = False
                else:
                    print(f"ok: {name} regenerates byte-exact")
            sys.exit(0 if ok else 1)

    os.makedirs(out, exist_ok=True)
    write_gltf(os.path.join(out, "skin_strip.gltf"))
    write_glb(os.path.join(out, "skin_strip.glb"))
    with open(os.path.join(out, "skin_blend.lila"), "w") as f:
        f.write(CART)
    print(f"wrote skin_strip.gltf / skin_strip.glb / skin_blend.lila -> {out}")


if __name__ == "__main__":
    main()
