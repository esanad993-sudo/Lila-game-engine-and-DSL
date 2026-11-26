#!/usr/bin/env python3
"""gen_v58_fixture_multi.py — the v58 #mesh-name-selector fixture generator.

THE RUNG (the consumer-surface backlog's next named item after v57): a
declared mesh path may carry a `#<name>` fragment — `mesh wing from
"ship.glb#wing"` — selecting ONE mesh from a multi-mesh glTF by its exact
`name` member. The selection is a VIEW, not a transform: the picked mesh
decodes through the identical per-mesh path (1 path = 1 entity becomes
1 selector = 1 entity), and the wire/engine/host surfaces do not move
one byte. This script authors the multi-mesh ship in TWO container forms
plus the alone-twin the equivalence proof rides:

  ship.gltf        the glTF door — JSON + embedded data-URI buffer
                   (the LEGAL ',' separator — the v57 find: the v46-v48
                   fixture .gltf siblings carry ':' and never compiled)
  ship.glb         the glTF door, binary container — JSON + BIN chunks
  wing_alone.gltf  the SAME buffer and views, the meshes array carrying
                   ONLY 'wing' — the file difference is exactly the mesh
                   list, so a byte-identical cart from `ship.gltf#wing`
                   proves the selector lands the same cells the alone
                   export would

GEOMETRY: THREE meshes in one file, all coordinates EVEN integers (exact
at f32/f64 at both parse widths):
  * 'wing'  — a 4-vert / 2-tri quad, x in [-8, 0], y in [0, 8]
  * 'hull'  — a 4-vert / 2-tri quad, x in [0, 8], y in [0, 16]
  * unnamed — a 3-vert / 1-tri fin, y in [-12, -4] (a mesh with NO name:
              it appears as '#2' in the selector's available-list fires
              and can never be selected — names are the only address)

THE CART: multi_sel.lila — the committed demo importing TWO entities from
the ONE file (the multi-mesh payoff 1-path-1-entity previously forced
apart), each drawn by the standing draw3d soup pass. scale 256.0 makes
the Q24.8 quantize the identity (file units land as-is).

REGEN CHECK: `--check` regenerates to a temp dir and cmp's against the
committed copies (the v44-v58 discipline: the committed fixture must be
regenerable byte-exact).
"""

import argparse
import base64
import json
import os
import struct
import sys

# ---- the three meshes (even integers only — exact everywhere) ------------

WING_VERTS = [(-8, 0, 0), (-8, 8, 0), (0, 8, 0), (0, 0, 0)]
WING_TRIS = [(0, 1, 2), (0, 2, 3)]

HULL_VERTS = [(0, 0, 0), (8, 0, 0), (8, 16, 0), (0, 16, 0)]
HULL_TRIS = [(0, 1, 2), (0, 2, 3)]

FIN_VERTS = [(-4, -4, 0), (4, -4, 0), (0, -12, 0)]
FIN_TRIS = [(0, 1, 2)]

NORMAL = (0.0, 0.0, 1.0)


def payload():
    """The buffer: per-mesh blocks — [pos | nrm | u16 idx] for wing, hull,
    fin (glTF byte order: f32 LE positions, f32 LE normals, u16 LE tris)."""
    blob = b""
    for verts, tris in ((WING_VERTS, WING_TRIS),
                        (HULL_VERTS, HULL_TRIS),
                        (FIN_VERTS, FIN_TRIS)):
        blob += b"".join(struct.pack("<3f", *v) for v in verts)
        blob += b"".join(struct.pack("<3f", *NORMAL) for _ in verts)
        blob += b"".join(struct.pack("<3H", *t) for t in tris)
    return blob


def gltf_json(embedded: bool, meshes: str) -> str:
    """The doc. `meshes` picks the authored mesh list: 'all' (ship) or
    'wing' (the alone twin — identical buffers/views/accessors, the meshes
    array alone differs)."""
    blocks = [
        (len(WING_VERTS) * 12, len(WING_VERTS) * 12, len(WING_TRIS) * 6),
        (len(HULL_VERTS) * 12, len(HULL_VERTS) * 12, len(HULL_TRIS) * 6),
        (len(FIN_VERTS) * 12, len(FIN_VERTS) * 12, len(FIN_TRIS) * 6),
    ]
    offs = [0]
    for pos, nrm, idx in blocks:
        offs.append(offs[-1] + pos + nrm + idx)
    views = []
    accs = []
    ai = 0
    for mi, (verts, tris) in enumerate(((WING_VERTS, WING_TRIS),
                                        (HULL_VERTS, HULL_TRIS),
                                        (FIN_VERTS, FIN_TRIS))):
        pos_b, nrm_b, idx_b = blocks[mi]
        base = offs[mi]
        views.append({"buffer": 0, "byteOffset": base, "byteLength": pos_b})
        views.append({"buffer": 0, "byteOffset": base + pos_b, "byteLength": nrm_b})
        views.append({"buffer": 0, "byteOffset": base + pos_b + nrm_b, "byteLength": idx_b})
        accs.append({"bufferView": ai, "componentType": 5126,
                     "count": len(verts), "type": "VEC3"})
        accs.append({"bufferView": ai + 1, "componentType": 5126,
                     "count": len(verts), "type": "VEC3"})
        accs.append({"bufferView": ai + 2, "componentType": 5123,
                     "count": len(tris) * 3, "type": "SCALAR"})
        ai += 3
    if meshes == "all":
        mesh_list = [
            {"name": "wing", "primitives": [
                {"mode": 4, "attributes": {"POSITION": 0, "NORMAL": 1},
                 "indices": 2}]},
            {"name": "hull", "primitives": [
                {"mode": 4, "attributes": {"POSITION": 3, "NORMAL": 4},
                 "indices": 5}]},
            {"primitives": [
                {"mode": 4, "attributes": {"POSITION": 6, "NORMAL": 7},
                 "indices": 8}]},
        ]
        nodes = [{"mesh": 0, "name": "Wing"},
                 {"mesh": 1, "name": "Hull"},
                 {"mesh": 2, "name": "Fin"}]
    else:  # the alone twin: only 'wing' is a declared mesh
        mesh_list = [
            {"name": "wing", "primitives": [
                {"mode": 4, "attributes": {"POSITION": 0, "NORMAL": 1},
                 "indices": 2}]},
        ]
        nodes = [{"mesh": 0, "name": "Wing"}]
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v58_fixture_multi.py"},
        "scene": 0,
        "scenes": [{"nodes": list(range(len(nodes)))}],
        "nodes": nodes,
        "buffers": [
            (
                {
                    "byteLength": offs[-1],
                    "uri": "data:application/octet-stream;base64,"
                           + base64.b64encode(payload()).decode(),
                }
                if embedded
                else {"byteLength": offs[-1]}
            )
        ],
        "bufferViews": views,
        "accessors": accs,
        "meshes": mesh_list,
    }
    # compact, sorted keys: deterministic bytes
    return json.dumps(doc, separators=(",", ":"), sort_keys=True)


def write_gltf(path, meshes):
    with open(path, "w") as f:
        f.write(gltf_json(embedded=True, meshes=meshes) + "\n")


def write_glb(path):
    js = gltf_json(embedded=False, meshes="all").encode()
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


CART = """// multi_sel.lila — the v58 #mesh-name-selector demo cart (the
// consumer-surface backlog's next named item: ONE multi-mesh file, TWO
// entities — the payoff the 1-path-1-entity law previously forced into
// one-mesh-per-file exports).
//
// ship.glb carries THREE meshes — 'wing', 'hull', and one unnamed fin —
// and the #mesh-name selector picks each named one into its own entity.
// The selection is a VIEW: `ship.glb#wing` bakes the IDENTICAL cart
// bytes to the same mesh exported alone (wing_alone.gltf — the negtest's
// equivalence gate), and both landings ride the unchanged v46 static-soup
// door: Q24.8 baked cells on the v6 cold-data trailer, zero engine bytes,
// zero wire changes. The unnamed fin is UNSELECTABLE by name (it lists as
// #2 in the selector's no-match fire — names are the only address).
mesh wing from "ship.glb#wing" scale 256.0;
mesh hull from "ship.glb#hull" scale 256.0;

game { title: "v58 MESH-NAME SELECTOR"  width: 256  height: 256 }

fn init() { }

fn update() {
  cam3(0.0, -20.0, 8.0, 0, 0);
}

fn draw() {
  draw3d(wing, 2, -1.0, 2.0, 0.0, 0, 0x66CCFFD0);
  draw3d(hull, 2, 1.0, 2.0, 0.0, 0, 0xFF9955D0);
}
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_multi)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "demo", "forge_multi")

    if args.check:
        import tempfile
        import filecmp
        with tempfile.TemporaryDirectory() as td:
            write_gltf(os.path.join(td, "ship.gltf"), meshes="all")
            write_glb(os.path.join(td, "ship.glb"))
            write_gltf(os.path.join(td, "wing_alone.gltf"), meshes="wing")
            with open(os.path.join(td, "multi_sel.lila"), "w") as f:
                f.write(CART)
            ok = True
            for name in ("ship.gltf", "ship.glb", "wing_alone.gltf", "multi_sel.lila"):
                a = os.path.join(td, name)
                b = os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print(f"REGEN MISMATCH: {name} != committed copy")
                    ok = False
                else:
                    print(f"ok: {name} regenerates byte-exact")
            sys.exit(0 if ok else 1)

    os.makedirs(out, exist_ok=True)
    write_gltf(os.path.join(out, "ship.gltf"), meshes="all")
    write_glb(os.path.join(out, "ship.glb"))
    write_gltf(os.path.join(out, "wing_alone.gltf"), meshes="wing")
    with open(os.path.join(out, "multi_sel.lila"), "w") as f:
        f.write(CART)
    print(f"wrote ship.gltf / ship.glb / wing_alone.gltf / multi_sel.lila -> {out}")


if __name__ == "__main__":
    main()
