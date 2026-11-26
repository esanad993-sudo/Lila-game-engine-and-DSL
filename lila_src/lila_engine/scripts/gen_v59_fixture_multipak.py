#!/usr/bin/env python3
"""gen_v59_fixture_multipak.py — the v59 .lilapak fixture generator (the
multi-mesh file through the PAK door's gate legs).

THE RUNG (the consumer-surface backlog's next named item after v58): ONE
multi-mesh glTF file -> TWO #mesh-name-selected MESH sections -> ONE
sealed .lilapak -> consumed by BOTH pak-door gate-leg families (the wgpu
host's native leg + the editor's web legs). The forge door already lands
the two selected sections (v58's GATE 3); the pak builder packs any
forgepack (v49); what no gate leg ever proved is the COMPOSITION — a pak
whose two meshes came out of ONE file, rendered per-mesh, depth-tested
together, texel-exact through each mesh's own UV set.

demo/forge_multipak/:
  * crate.gltf / crate.glb — the multi-mesh file, TWO containers of the
    same three meshes (all coordinates EVEN integers — exact at f32 and
    f64 at both parse widths; every UV dyadic):
      - 'lid'  : an 8x8-cell grid (cell 2), x,y in [0,16], z=0 —
                 UVs (i/8, j/8): each cell = EXACTLY ONE texel of the
                 8x8 four-quadrant art (cell centers are texel centers)
      - 'box'  : a 4x4-cell grid (cell 4), x,y in [0,16], z=0 — the
                 SAME footprint at a coarser subdivision (25 verts /
                 32 tris vs the lid's 81/128: two genuinely different
                 feeds), UVs ((1+i)/8, (1+j)/8): samples texels 1..4
                 of the 8x8 art — the uv range [1/8, 5/8] is NOT
                 centered at 0.5, so its quadrant boundary lands at
                 screen px 384 (the lid's at 256): the two solo
                 renders are pixel-DIFFERENT (the per-mesh selection's
                 non-vacuity pin — the centered-range vacuous catch)
      - unnamed: a 3-vert / 1-tri fin (y in [-12,-4]) — UNSELECTABLE by
                 name (names are the only address); the file carries
                 THREE meshes while the pak carries TWO MESH sections —
                 the selector's filter, provable non-vacuity
  * lid_alone.gltf — the alone twin (identical buffers/views/accessors,
    the meshes array carrying ONLY 'lid'): the pak-door EQUIVALENCE rides
    it — the MESH region forged from crate.glb#lid must be byte-identical
    to the region forged from the alone export (the selector is a VIEW,
    v58's cart-level claim extended to the FGM1/region level)
  * multipak.lila + assets.lilaforge — the minimal sidecar cart (the
    standing law: the cartridge is byte-identical with or without the
    forge run) + the mapping `mesh Lid = crate.glb#lid tex #tex0` /
    `mesh Box = crate.glb#box tex #tex0`
  * the forge run -> game.lilapak + game.lilamanifest (committed; tex8.ppm
    copied from demo/forge_pak — the same 8x8 four-quadrant art every pak
    fixture uses)

--check: regenerate the sources + re-forge into a temp dir and prove the
committed outputs byte-identical (regen-exact, the v49/v51/v58 discipline).
"""
import argparse
import base64
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "demo", "forge_multipak")
LILAC = os.path.join(ROOT, "compiler", "target", "release", "lilac")

NORMAL = (0.0, 0.0, 1.0)

# ---- mesh 'lid': 8x8 cells, cell 2, uv (i/8, j/8) — one texel per cell ----
LID_N = 8
LID_CELL = 2


def lid_verts():
    return [(_i * LID_CELL, _j * LID_CELL, 0) for _j in range(LID_N + 1) for _i in range(LID_N + 1)]


def lid_uvs():
    return [(_i / 8.0, _j / 8.0) for _j in range(LID_N + 1) for _i in range(LID_N + 1)]


def lid_tris():
    out = []
    for _j in range(LID_N):
        for _i in range(LID_N):
            a = _j * (LID_N + 1) + _i
            b = a + 1
            c = a + (LID_N + 1)
            d = c + 1
            out.append((a, c, b))
            out.append((b, c, d))
    return out


# ---- mesh 'box': 4x4 cells, cell 4, uv ((1+i)/8, (1+j)/8) — texels 1..4 ----
# (the uv range [1/8, 5/8] is deliberately NOT centered at 0.5: its
# quadrant boundary lands at screen px 384, the lid's at 256 — the two
# solo renders are pixel-DIFFERENT, the per-mesh selection's pin. A
# centered range would be quadrant-EQUIVALENT to the lid's map — same
# boundary pixel, same colors, identical renders — the vacuous catch.)
BOX_N = 4
BOX_CELL = 4
BOX_UV0 = 1.0 / 8.0


def box_verts():
    return [(_i * BOX_CELL, _j * BOX_CELL, 0) for _j in range(BOX_N + 1) for _i in range(BOX_N + 1)]


def box_uvs():
    return [(BOX_UV0 + _i / 8.0, BOX_UV0 + _j / 8.0) for _j in range(BOX_N + 1) for _i in range(BOX_N + 1)]


def box_tris():
    out = []
    for _j in range(BOX_N):
        for _i in range(BOX_N):
            a = _j * (BOX_N + 1) + _i
            b = a + 1
            c = a + (BOX_N + 1)
            d = c + 1
            out.append((a, c, b))
            out.append((b, c, d))
    return out


# ---- mesh: the unnamed fin (3 verts / 1 tri, y in [-12,-4]) ----
FIN_VERTS = [(-4, -4, 0), (4, -4, 0), (0, -12, 0)]
FIN_UVS = [(0.0, 0.0), (0.5, 0.0), (0.25, 0.5)]
FIN_TRIS = [(0, 1, 2)]

MESHES = [
    ("lid", lid_verts, lid_uvs, lid_tris),
    ("box", box_verts, box_uvs, box_tris),
    (None, lambda: FIN_VERTS, lambda: FIN_UVS, lambda: FIN_TRIS),
]


def payload():
    """The buffer: per-mesh blocks — [pos f32 | nrm f32 | uv f32x2 | idx u16]."""
    blob = b""
    for name, vfn, ufn, tfn in MESHES:
        verts, uvs, tris = vfn(), ufn(), tfn()
        blob += b"".join(struct.pack("<3f", *v) for v in verts)
        blob += b"".join(struct.pack("<3f", *NORMAL) for _ in verts)
        blob += b"".join(struct.pack("<2f", *uv) for uv in uvs)
        blob += b"".join(struct.pack("<3H", *t) for t in tris)
    return blob


def gltf_json(embedded: bool, meshes: str) -> str:
    """The doc. `meshes` picks the authored mesh list: 'all' (crate) or
    'lid' (the alone twin — identical buffers/views/accessors, the meshes
    array alone differs)."""
    views = []
    accs = []
    ai = 0
    off = 0
    mesh_list = []
    nodes = []
    for mi, (name, vfn, ufn, tfn) in enumerate(MESHES):
        verts, uvs, tris = vfn(), ufn(), tfn()
        if meshes == "lid" and name != "lid":
            continue  # the alone twin: only 'lid' is a declared mesh
        pos_b = len(verts) * 12
        nrm_b = len(verts) * 12
        uv_b = len(verts) * 8
        idx_b = len(tris) * 6
        views.append({"buffer": 0, "byteOffset": off, "byteLength": pos_b})
        views.append({"buffer": 0, "byteOffset": off + pos_b, "byteLength": nrm_b})
        views.append({"buffer": 0, "byteOffset": off + pos_b + nrm_b, "byteLength": uv_b})
        views.append({"buffer": 0, "byteOffset": off + pos_b + nrm_b + uv_b, "byteLength": idx_b})
        accs.append({"bufferView": ai, "componentType": 5126, "count": len(verts), "type": "VEC3"})
        accs.append({"bufferView": ai + 1, "componentType": 5126, "count": len(verts), "type": "VEC3"})
        accs.append({"bufferView": ai + 2, "componentType": 5126, "count": len(verts), "type": "VEC2"})
        accs.append({"bufferView": ai + 3, "componentType": 5123, "count": len(tris) * 3, "type": "SCALAR"})
        ai += 4
        prim = {"mode": 4,
                "attributes": {"POSITION": ai - 4, "NORMAL": ai - 3, "TEXCOORD_0": ai - 2},
                "indices": ai - 1}
        entry = {"primitives": [prim]}
        if name:
            entry["name"] = name
            nodes.append({"mesh": len(mesh_list), "name": name.capitalize()})
        else:
            nodes.append({"mesh": len(mesh_list)})
        mesh_list.append(entry)
        off += pos_b + nrm_b + uv_b + idx_b
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v59_fixture_multipak.py"},
        "scene": 0,
        "scenes": [{"nodes": list(range(len(nodes)))}],
        "nodes": nodes,
        "buffers": [
            (
                {
                    "byteLength": off,
                    "uri": "data:application/octet-stream;base64,"
                           + base64.b64encode(payload()).decode(),
                }
                if embedded
                else {"byteLength": off}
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
    out = b"glTF" + struct.pack("<II", 2, 0)
    out += struct.pack("<II", len(js), 0x4E4F534A) + js
    out += struct.pack("<II", len(body), 0x004E4942) + body
    total = 12 + 8 + len(js) + 8 + len(body)
    out = out[:8] + struct.pack("<I", total) + out[12:]
    with open(path, "wb") as f:
        f.write(out)


CART = """// multipak.lila — the v59 multi-mesh pak demo cart (the
// consumer-surface backlog's next named item after v58: ONE multi-mesh
// file through the PAK door's gate legs).
//
// The forge run over this cart + assets.lilaforge seals game.lilapak:
// TWO MESH sections (#mesh-name-selected out of the ONE crate.glb —
// 'lid' and 'box'), both bound to #tex0, plus the atlas family. The
// cart itself stays minimal (the standing law: the cartridge is
// byte-identical with or without the forge run) — the pak is a sidecar
// consumed by the wgpu host's --probe-pak3 leg and the editor's pak
// viewport legs, not by this draw loop.
game { title: "MULTIPAKDEMO"  width: 96  height: 96  wrap: false }

sprite #tex0 (4) { poly [ -4,-4, 4,-4, 4,4, -4,4 ] fill: 0x777777 }

global { ang: ang = 0 }

fn init() {
}

fn update() {
  ang += 13;
}

fn draw() {
  draw(#tex0, 48.0, 48.0, 0, 1.0, 0xFFFFFFFF);
}
"""

MAPPING = """# v59 multi-mesh pak fixture mapping — ONE multi-mesh file, TWO
# #mesh-name-selected entities, both bound to the standing 8x8
# four-quadrant art. The file crate.glb carries THREE meshes ('lid',
# 'box', one unnamed fin); the selectors land the two named ones as TWO
# MESH sections in one forgepack -> one sealed .lilapak.
# scripts/gen_v59_fixture_multipak.py --check pins the regen byte-exact
# against the committed game.lilapak.
sprite #tex0 = tex8.ppm
mesh Lid = crate.glb#lid tex #tex0
mesh Box = crate.glb#box tex #tex0
"""


def forge(cwd):
    return subprocess.run([LILAC, "forge", "multipak.lila", "--assets", "assets.lilaforge"],
                          cwd=cwd, capture_output=True, text=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_multipak)")
    ap.add_argument("--check", action="store_true",
                    help="regen to a temp dir and cmp against the committed copies")
    args = ap.parse_args()

    out = args.out or FIX

    if args.check:
        import filecmp
        ok = True
        with tempfile.TemporaryDirectory() as td:
            # 1. the generator-owned sources regenerate byte-exact
            gen = os.path.join(td, "gen")
            os.makedirs(gen, exist_ok=True)
            write_gltf(os.path.join(gen, "crate.gltf"), meshes="all")
            write_glb(os.path.join(gen, "crate.glb"))
            write_gltf(os.path.join(gen, "lid_alone.gltf"), meshes="lid")
            with open(os.path.join(gen, "multipak.lila"), "w") as f:
                f.write(CART)
            with open(os.path.join(gen, "assets.lilaforge"), "w") as f:
                f.write(MAPPING)
            for name in ("crate.gltf", "crate.glb", "lid_alone.gltf",
                         "multipak.lila", "assets.lilaforge"):
                a, b = os.path.join(gen, name), os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print("REGEN MISMATCH: %s != committed copy" % name)
                    ok = False
            # 2. the forge run is byte-exact against the committed outputs
            # (a plain COPY tree, no symlinks — the sandbox policy blocks
            # link creation; no path rewrites needed: the mapping's paths
            # are all fixture-local)
            fx = os.path.join(td, "x")
            os.makedirs(fx, exist_ok=True)
            for name in ("multipak.lila", "assets.lilaforge", "tex8.ppm"):
                shutil.copy(os.path.join(out, name), os.path.join(fx, name))
            shutil.copy(os.path.join(gen, "crate.glb"), os.path.join(fx, "crate.glb"))
            r = forge(fx)
            if r.returncode != 0:
                print("FAIL: forge run: %s" % r.stderr[-500:])
                ok = False
            else:
                for name in ("game.lilapak", "game.lilamanifest"):
                    a, b = os.path.join(fx, name), os.path.join(out, name)
                    if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                        print("FAIL: committed %s drifted from the regen" % name)
                        ok = False
        print("gen_v59_fixture_multipak --check: %s" % ("PASS" if ok else "FAIL"))
        sys.exit(0 if ok else 1)

    # generate: write the sources + run the forge in the fixture dir
    os.makedirs(out, exist_ok=True)
    write_gltf(os.path.join(out, "crate.gltf"), meshes="all")
    write_glb(os.path.join(out, "crate.glb"))
    write_gltf(os.path.join(out, "lid_alone.gltf"), meshes="lid")
    with open(os.path.join(out, "multipak.lila"), "w") as f:
        f.write(CART)
    with open(os.path.join(out, "assets.lilaforge"), "w") as f:
        f.write(MAPPING)
    src_tex = os.path.join(ROOT, "demo", "forge_pak", "tex8.ppm")
    if not os.path.exists(src_tex):
        print("FAIL: tex8.ppm source missing (%s)" % src_tex)
        return 1
    shutil.copy(src_tex, os.path.join(out, "tex8.ppm"))
    # the cart builds first (the forge needs the .libyte)
    r = subprocess.run([LILAC, "build", "multipak.lila"], cwd=out,
                       capture_output=True, text=True)
    if r.returncode != 0:
        print("FAIL: cart build: %s" % r.stderr[-500:])
        return 1
    r = forge(out)
    if r.returncode != 0:
        print("FAIL: forge run: %s" % r.stderr[-500:])
        return 1
    print(r.stdout)
    import hashlib
    for name in ("game.lilapak", "game.lilamanifest", "multipak.libyte"):
        p = os.path.join(out, name)
        print("%s  %s" % (hashlib.sha256(open(p, "rb").read()).hexdigest(), name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
