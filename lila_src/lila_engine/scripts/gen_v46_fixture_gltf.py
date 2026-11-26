#!/usr/bin/env python3
"""gen_v46_fixture_gltf.py — the v46 two-door mesh fixture generator.

THE RUNG: glTF-in (P26.2) — the second mesh door. This script authors ONE
geometry in THREE container forms whose decode is byte-identical:

  lattice.obj   the Wavefront door (v23.2) — v/f text, positions only
  lattice.gltf  the glTF door (v46) — JSON + external lattice.bin
  lattice.glb   the glTF door, binary container — JSON chunk + BIN chunk
  lattice.bin   the shared payload: 17x17 f32 positions + u16 indices

BYTE-IDENTITY BY CONSTRUCTION: every coordinate is a small INTEGER —
exactly representable in f32 and in f64-at-both-parse-paths (OBJ parses
decimal text to f64, glTF carries f32 and widens exactly), so the OBJ and
glTF doors converge on the same welded tables, the same quantized FGM1
section, and the same baked Q24.8 cartridge cells. No rounding luck.

GEOMETRY: a 16x16-cell height field (17x17 verts, 512 triangles) — big
enough to exercise weld (shared corners), vertex-cache reordering, FIVE
meshlets (64v/124t caps), and a LOD ladder with levels; small enough to
review. Height h(i,j) = ((3*i) ^ (5*j)) % 7 — deterministic, integer,
no external state.

REGEN CHECK: `--check` regenerates to stdout-comparable temp files and
cmp's them against the committed copies (the v44/v45 discipline: the
committed fixture must be regenerable byte-exact).
"""

import argparse
import json
import os
import struct
import sys

N = 16  # cells per side
STEP = 16  # integer world units per cell (keeps every coord a small int)


def height(i: int, j: int) -> int:
    return ((3 * i) ^ (5 * j)) % 7


def positions():
    """17x17 integer grid, row-major (j outer, i inner)."""
    out = []
    for j in range(N + 1):
        for i in range(N + 1):
            out.append((i * STEP, j * STEP, height(i, j) * 8))
    return out


def triangles():
    """Two tris per cell, the SAME split+orientation through both doors."""
    out = []
    for j in range(N):
        for i in range(N):
            v00 = j * (N + 1) + i
            v10 = v00 + 1
            v01 = v00 + (N + 1)
            v11 = v01 + 1
            # CCW when viewed from +Z: (00,10,11) and (00,11,01)
            out.append((v00, v10, v11))
            out.append((v00, v11, v01))
    return out


def write_obj(path):
    lines = [
        "# v46 two-door fixture: 16x16 integer height field (see",
        "# scripts/gen_v46_fixture_gltf.py — the .gltf/.glb twins decode",
        "# byte-identically through the weld/quantize/meshlet/LOD chain)",
    ]
    for (x, y, z) in positions():
        lines.append(f"v {x} {y} {z}")
    for (a, b, c) in triangles():
        lines.append(f"f {a + 1} {b + 1} {c + 1}")
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")


def payload():
    """The .bin: f32 LE positions + u16 LE indices (glTF byte order)."""
    pos = positions()
    tri = triangles()
    blob = b"".join(struct.pack("<3f", x, y, z) for (x, y, z) in pos)
    blob += b"".join(struct.pack("<3H", a, b, c) for (a, b, c) in tri)
    return blob


def gltf_json(embedded: bool) -> str:
    n_pos = len(positions())          # 289
    n_tri = len(triangles())          # 512
    pos_bytes = n_pos * 12            # 3468
    idx_bytes = n_tri * 3 * 2         # 3072
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v46_fixture_gltf.py"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": "Lattice"}],
        "buffers": [
            (
                {"byteLength": pos_bytes + idx_bytes,
                 "uri": "data:application/octet-stream;base64,"
                 + b64(payload())}
                if embedded
                else {"byteLength": pos_bytes + idx_bytes, "uri": "lattice.bin"}
            )
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": pos_bytes},
            {"buffer": 0, "byteOffset": pos_bytes, "byteLength": idx_bytes},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126,
             "count": n_pos, "type": "VEC3",
             "min": [0, 0, 0], "max": [N * STEP, N * STEP, 48]},
            {"bufferView": 1, "componentType": 5123,
             "count": n_tri * 3, "type": "SCALAR"},
        ],
        "meshes": [
            {"name": "Lattice",
             "primitives": [{"mode": 4,
                              "attributes": {"POSITION": 0},
                              "indices": 1}]}
        ],
    }
    # compact, sorted keys: deterministic bytes
    return json.dumps(doc, separators=(",", ":"), sort_keys=True)


def write_gltf(path, binpath):
    with open(binpath, "wb") as f:
        f.write(payload())
    with open(path, "w") as f:
        f.write(gltf_json(embedded=False) + "\n")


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
    import base64
    return base64.b64encode(data).decode()


CART = """// v46_mesh.lila — the glTF-door demo cart (P26.2: the second mesh door).
// The lattice rides the baked v6 cold-data trailer exactly as the OBJ door
// bakes it (integer coords: byte-identical cells, proven by the suite).
mesh lat from "lattice.gltf" scale 1.0;

game { title: "v46 MESH DOORS"  width: 512  height: 512 }

global { ang: ang = 0 }

fn init() {
}

fn update() {
  ang += 13;
}

fn draw() {
  // the whole height field through the baked plane — 512 tris
  draw3d(lat, 512, 256.0, 256.0, 0.0, ang, 0x66CCFFD0);
}
"""

MAPPING = """# v46 three-door forge mapping — the SAME geometry through every
# container the mesh door claims. The forgepack's three MESH sections must
# be byte-identical (the two-door gate, run at forge scale by
# scripts/v46_negtest.sh).
mesh LatticeObj = lattice.obj
mesh LatticeGltf = lattice.gltf
mesh LatticeGlb = lattice.glb
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_mesh)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "demo", "forge_mesh")
    os.makedirs(out, exist_ok=True)

    files = {}
    write_obj(os.path.join(out, "lattice.obj"))
    write_gltf(os.path.join(out, "lattice.gltf"), os.path.join(out, "lattice.bin"))
    write_glb(os.path.join(out, "lattice.glb"))
    with open(os.path.join(out, "v46_mesh.lila"), "w") as f:
        f.write(CART)
    with open(os.path.join(out, "assets.lilaforge"), "w") as f:
        f.write(MAPPING)

    if args.check:
        import tempfile
        import filecmp
        tmp = tempfile.mkdtemp(prefix="lila_v46_check_")
        main_check(tmp)
        ok = True
        for name in ["lattice.obj", "lattice.bin", "lattice.gltf",
                     "lattice.glb", "v46_mesh.lila", "assets.lilaforge"]:
            committed = os.path.join(out, name)
            fresh = os.path.join(tmp, name)
            if not filecmp.cmp(committed, fresh, shallow=False):
                print(f"CHECK FAILED: {name} differs from regen", file=sys.stderr)
                ok = False
        print("regen check: " + ("OK (byte-exact)" if ok else "FAILED"))
        sys.exit(0 if ok else 1)
    print(f"v46 fixture written to {out}")


def main_check(tmp):
    """Regenerate everything into tmp for the --check cmp."""
    write_obj(os.path.join(tmp, "lattice.obj"))
    write_gltf(os.path.join(tmp, "lattice.gltf"), os.path.join(tmp, "lattice.bin"))
    write_glb(os.path.join(tmp, "lattice.glb"))
    with open(os.path.join(tmp, "v46_mesh.lila"), "w") as f:
        f.write(CART)
    with open(os.path.join(tmp, "assets.lilaforge"), "w") as f:
        f.write(MAPPING)


if __name__ == "__main__":
    main()
