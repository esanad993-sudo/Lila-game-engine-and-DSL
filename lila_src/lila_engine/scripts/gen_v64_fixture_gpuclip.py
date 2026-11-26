#!/usr/bin/env python3
"""gen_v64_fixture_gpuclip.py — the v64 clip-driving GPU-leg fixture generator.

THE RUNG (the queue's named head after v63): a DEDICATED GPU leg where an
ANIMATION CLIP — the keyframe tracks the compiler lands from a glTF's
`animations` — drives rendered geometry on the wgpu host through the v34
content-tracked re-upload class. Every standing GPU mesh fixture feeds
HAND-AUTHORED arrays; the clip arrays (rig + clips, the v47/v48 landings)
had NO GPU consumer (draw3di emits stream bytes only — no mesh record, no
feed surface). This fixture closes that gap: a skinned+animated glb whose
compiler-landed clip arrays pose a quad chain per the documented recipe,
drawn through draw3dit (the v32 GPU feed) and pinned pixel-exact.

THE GEOMETRY (8 verts / 4 tris, every coordinate an EVEN integer — exact
at f32/f64 and in the Q24.8 algebra; the camera (0,-100,0) yaw 0 pitch 0
makes every projection hand-derivable):
  quad A (verts 0-3, rigid joint 0): x in [16,48], z in [-32,32] — the
    RIGHT side of the 96x96 target at fwd 100
  quad B (verts 4-7, rigid joint 1): x in [-48,-16], z in [-32,-8] — the
    BOTTOM-left corner; SOLID-BLUE UVs (all four corners sample inside the
    blue quadrant of the tex8 carrier, so B's texels are unambiguous and
    discriminative against A's quadrant colors wherever their footprints
    cross)

THE CHASSIS: j1 is j0's CHILD (node 0 children [1]) — the parent-chain
proof rides B (j1's CONSTANT track still rides the root's walk). Rest TRS:
  j0: translation (0,0,0)         G0 = I
  j1: translation (0,2,0)          G1 = T(0,2,0)
  IBM0 = inv(G0) = I         IBM1 = inv(G1) = T(0,-2,0)
All integers -> exact f32, exact Q24.8 cells; at keyframe 0 (t=0: identity
rotations, rest translations) the posed verts equal the bind EXACTLY.

THE CLIP ("swing", c0) — grid [0, 1, 2] s, t = tick * 0.25 (4 frames per
key: f1 t=0, f5 t=1, f9 t=2):
  j0 ROTATION: identity -> identity -> (0,1,0,0) — the 180-degree Y spin.
    Keys 0/1 identity make every probed frame on span [0,1] EXACT (the
    nlerp of identical unit quats is the identity); key 2 is EXACT unit
    cells (0,256,0,0) and the spin preserves facing (180 deg in-plane
    about the view axis), so the CPU raster and the GPU agree.
  j0 TRANSLATION: (0,0,0) -> (32,0,0) -> (0,0,0) — the out-and-back walk
    (f3 T=16 at alpha 0.5, f5 T=32 at the key, exact dyadic fixed lerp).
  j1: NO channels — the CONSTANT track class (its rows land as rest
    repeated, the v48 law).

REGEN CHECK: `--check` regenerates the .glb to a temp dir and cmp's
against the committed copy (the v44+ discipline: the committed binary
fixture must be regenerable byte-exact).
"""

import argparse
import filecmp
import json
import os
import struct
import sys
import tempfile

# ---- the geometry (even integers, hand-derivable projections) ----
VERTS = [
    (16, 0, -32),   # v0 quad A BL (rigid joint 0)
    (48, 0, -32),   # v1 quad A BR
    (48, 0, 32),    # v2 quad A TR
    (16, 0, 32),    # v3 quad A TL
    (-48, 0, -32),  # v4 quad B BL (rigid joint 1)
    (-16, 0, -32),  # v5 quad B BR
    (-16, 0, -8),   # v6 quad B TR
    (-48, 0, -8),   # v7 quad B TL
]
TRIS = [
    (0, 1, 2),
    (0, 2, 3),
    (4, 5, 6),
    (4, 6, 7),
]
JOINTS_PER_VERT = [
    (0, 0, 0, 0),  # v0..v3 quad A
    (0, 0, 0, 0),
    (0, 0, 0, 0),
    (0, 0, 0, 0),
    (1, 1, 1, 1),  # v4..v7 quad B (padded slots repeat the id)
    (1, 1, 1, 1),
    (1, 1, 1, 1),
    (1, 1, 1, 1),
]
WEIGHTS_PER_VERT = [
    (1.0, 0.0, 0.0, 0.0),  # rigid binds: sum == 256 cells exactly
] * 8

# ---- the chassis (node rest TRS + hierarchy) ----
NODE0_TR = (0.0, 0.0, 0.0)
NODE1_TR = (0.0, 2.0, 0.0)
IBM0 = (1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1)      # inv(I)
IBM1 = (1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -2.0, 0, 1)   # inv(T(0,2,0))

# ---- the clip ("swing") ----
C0_TIMES = (0.0, 1.0, 2.0)
C0_ROT = [
    (0.0, 0.0, 0.0, 1.0),  # 0 deg   (exact unit cells)
    (0.0, 0.0, 0.0, 1.0),  # 0 deg   (span [0,1] stays identity at any alpha)
    (0.0, 1.0, 0.0, 0.0),  # 180 deg (exact unit cells: 0,256,0,0)
]
C0_TR = [
    (0.0, 0.0, 0.0),       # kf0 = j0's rest (the disciplined export)
    (32.0, 0.0, 0.0),      # kf1 = the walk's apex (f5 pins it)
    (0.0, 0.0, 0.0),       # kf2 = home + the spin (f9 pins it)
]

# buffer section sizes, glTF byte order
SIZES = (96, 24, 32, 128, 128, 12, 48, 36)


def payload():
    """The buffer: f32 positions + u16 indices + u8 JOINTS_0 + f32 WEIGHTS_0
    + f32 IBMs + the clip data (grid / rot / tr)."""
    blob = b"".join(struct.pack("<3f", *v) for v in VERTS)
    blob += b"".join(struct.pack("<3H", *t) for t in TRIS)
    blob += b"".join(bytes(r) for r in JOINTS_PER_VERT)
    blob += b"".join(struct.pack("<4f", *w) for w in WEIGHTS_PER_VERT)
    blob += struct.pack("<16f", *IBM0) + struct.pack("<16f", *IBM1)
    blob += b"".join(struct.pack("<f", t) for t in C0_TIMES)
    blob += b"".join(struct.pack("<4f", *r) for r in C0_ROT)
    blob += b"".join(struct.pack("<3f", *t) for t in C0_TR)
    return blob


def doc_json():
    """The GLB JSON chunk (buffer 0, no uri)."""
    offs = []
    o = 0
    for n in SIZES:
        offs.append(o)
        o += n
    views = [
        {"buffer": 0, "byteOffset": offs[i], "byteLength": n}
        for i, n in enumerate(SIZES)
    ]
    accessors = [
        {"bufferView": 0, "componentType": 5126, "count": 8, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5123, "count": 12, "type": "SCALAR"},
        {"bufferView": 2, "componentType": 5121, "count": 8, "type": "VEC4"},
        {"bufferView": 3, "componentType": 5126, "count": 8, "type": "VEC4"},
        {"bufferView": 4, "componentType": 5126, "count": 2, "type": "MAT4"},
        {"bufferView": 5, "componentType": 5126, "count": 3, "type": "SCALAR"},
        {"bufferView": 6, "componentType": 5126, "count": 3, "type": "VEC4"},
        {"bufferView": 7, "componentType": 5126, "count": 3, "type": "VEC3"},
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
            }
        ],
        "buffers": [{"byteLength": sum(SIZES)}],
        "bufferViews": views,
        "accessors": accessors,
        "meshes": [
            {
                "name": "GPUCLIP",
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
    return json.dumps(doc, indent=1) + "\n"


def glb_bytes():
    blob = payload()
    json_bytes = doc_json().encode()
    while len(json_bytes) % 4 != 0:
        json_bytes += b" "
    glb = b"glTF" + struct.pack("<II", 2, 0)
    glb += struct.pack("<II", len(json_bytes), 0x4E4F534A)
    glb += json_bytes
    glb += struct.pack("<II", len(blob), 0x004E4942)
    glb += blob
    glb = bytearray(glb)
    glb[8:12] = struct.pack("<I", len(glb))
    return bytes(glb)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None,
                    help="output dir (default: hosting/examples/wgpu_host)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copy")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "hosting", "examples", "wgpu_host")

    if args.check:
        with tempfile.TemporaryDirectory() as td:
            tmp = os.path.join(td, "gpu_probe_clip.glb")
            with open(tmp, "wb") as f:
                f.write(glb_bytes())
            committed = os.path.join(out, "gpu_probe_clip.glb")
            if not os.path.exists(committed) or not filecmp.cmp(tmp, committed, shallow=False):
                print("REGEN MISMATCH: gpu_probe_clip.glb != committed copy")
                sys.exit(1)
            print("ok: gpu_probe_clip.glb regenerates byte-exact")
            sys.exit(0)

    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "gpu_probe_clip.glb"), "wb") as f:
        f.write(glb_bytes())
    print(f"wrote gpu_probe_clip.glb -> {out}")


if __name__ == "__main__":
    main()
