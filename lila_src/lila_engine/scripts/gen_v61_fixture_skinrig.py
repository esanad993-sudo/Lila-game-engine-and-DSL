#!/usr/bin/env python3
"""gen_v61_fixture_skinrig.py — the v61 skinned-FGM1 fixture generator.

THE RUNG (the consumer-surface backlog's head after v60): the FGM1 forge
door OPENS to skins — a skinned glTF lands TWO sections in one forgepack
(the MESH half, the standing bind-pose FGM1 contract, byte-identical for
byte-identical inputs + the RIG1 half: parents-first slots, column-major
IBMs, rest TRS, and the per-vertex influence rows in PACKED order), both
sealed into the .lilapak where the runtime skips non-MESH regions (zero
engine bytes) and the C SDK's raw region API serves the rig's bytes.

demo/forge_skinrig/:
  * rigstrip.gltf / rigstrip.glb — the skinned file, TWO containers of
    the same payload. THREE joints as a CHAIN (root -> mid -> tip), the
    skin's joints array deliberately NOT parents-first ([2, 0, 1]: the
    importer's parents-first reorder + its joint_remap get exercised end
    to end — the landed slots are node0=0, node1=1, node2=2 while the
    file's JOINTS_0 values index the OLD space). All coordinates EVEN
    integers (exact at f32/f64 at both parse widths); every weight is
    0.25/0.5/0.75/1.0/0.33+0.34-class — the residual-absorption law AND
    the rigid-bind cell 256 (the u16-width reason) both pinned:
      - v0: rigid bind to joint 0            -> w cells [256, 0, 0, 0]
      - v1: [128, 128] halves across 0/1
      - v2: thirds [0.33, 0.33, 0.34]        -> [84, 84, 88] (sum 256
            EXACT — the max slot absorbs the residual)
      - v3: the same influence SET as v2 but in a different slot ORDER
            ([0.34, 0.33, 0.33] on joints [2, 0, 1]) — the slot-space
            remap pinned from both directions
      - v5/v7: rigid binds to joints 2 and 1 -> cell 256 again
    8 verts / 6 tris / 8 DISTINCT positions (nothing welds: welded ==
    src == 8 — the ride's count law) / authored NORMALs + dyadic UVs.
    No animations, no morph targets (each fires/note-drops elsewhere).
  * rigskin.lila + assets.lilaforge — the minimal sidecar cart (the
    standing law: the cartridge is byte-identical with or without the
    forge run) + the one-line mapping `mesh Rig = rigstrip.glb`.
  * the forge run -> game.forgepack + game.lilapak + game.lilamanifest
    (committed; regen byte-exact via --check).

--check: regenerate the sources + re-forge into a temp dir and prove the
committed outputs byte-identical, PLUS the TWO-CONTAINER proof (the pack
forged from rigstrip.gltf == the pack forged from rigstrip.glb — byte
identical forgepack AND lilapak).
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
FIX = os.path.join(ROOT, "demo", "forge_skinrig")
LILAC = os.path.join(ROOT, "compiler", "target", "release", "lilac")

NORMAL = (0.0, 0.0, 1.0)

# ---- the rig: a 3-joint chain, rest translations even integers ----
# nodes: 0 root (0,0,0) -> 1 mid (2,0,0) -> 2 tip (0,2,0); node 3 is the
# mesh-instantiating node (a scene root, NOT in the joint list).
NODES = [
    {"name": "root", "translation": [0.0, 0.0, 0.0], "children": [1]},
    {"name": "mid", "translation": [2.0, 0.0, 0.0], "children": [2]},
    {"name": "tip", "translation": [0.0, 2.0, 0.0]},
    {"name": "strip", "mesh": 0},
]
# the skin's joints array — deliberately NOT parents-first: slot0=node2
# (tip), slot1=node0 (root), slot2=node1 (mid). The importer re-orders
# parents-first (node0->slot0, node1->slot1, node2->slot2) and remaps the
# per-vertex joint ids through joint_remap.
SKIN_JOINTS = [2, 0, 1]

# ---- the strip: 8 verts / 6 tris, all positions distinct EVEN integers ----
VERTS = [
    (0, 0, 0),
    (4, 0, 0),
    (8, 0, 0),
    (0, 4, 0),
    (4, 4, 0),
    (8, 4, 0),
    (2, 8, 0),
    (6, 8, 0),
]
UVS = [
    (0.0, 0.0), (0.5, 0.0), (1.0, 0.0),
    (0.0, 0.5), (0.5, 0.5), (1.0, 0.5),
    (0.25, 1.0), (0.75, 1.0),
]
TRIS = [
    (0, 1, 3), (1, 4, 3),
    (1, 2, 4), (2, 5, 4),
    (3, 4, 6), (4, 7, 6),
]

# ---- the influences, in the FILE's ORIGINAL slot space ----
# (node2=slot0, node0=slot1, node1=slot2)
JOINTS_OLD = [
    (1, 0, 0, 0),   # v0: node0 rigid
    (1, 2, 0, 0),   # v1: node0+node1 halves
    (1, 2, 0, 0),   # v2: node0/node1/node2 thirds (slots 1,2,0)
    (0, 1, 2, 0),   # v3: node2/node0/node1 (the same set, other order)
    (2, 0, 0, 0),   # v4: node1+node2 halves
    (0, 0, 0, 0),   # v5: node2 rigid
    (1, 0, 0, 0),   # v6: node0@0.25 + node2@0.75
    (2, 0, 0, 0),   # v7: node1 rigid
]
WEIGHTS = [
    (1.0, 0.0, 0.0, 0.0),
    (0.5, 0.5, 0.0, 0.0),
    (0.33, 0.33, 0.34, 0.0),
    (0.34, 0.33, 0.33, 0.0),
    (0.5, 0.5, 0.0, 0.0),
    (1.0, 0.0, 0.0, 0.0),
    (0.25, 0.75, 0.0, 0.0),
    (1.0, 0.0, 0.0, 0.0),
]

# ---- the IBMs, per-joint in the SKIN's joints (old-slot) order ----
# column-major f32x16, translation in cells 12/13/14 — the cell order pin.
# old slot0 = node2 (tip): bind at (2,2) -> translate(-2,-2,0)
# old slot1 = node0 (root): identity
# old slot2 = node1 (mid): bind at (2,0) -> translate(-2,0,0)
IDENT = (1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0)


def ibm(tx, ty, tz):
    m = list(IDENT)
    m[12], m[13], m[14] = float(tx), float(ty), float(tz)
    return tuple(m)


IBMS = [ibm(-2, -2, 0), ibm(0, 0, 0), ibm(-2, 0, 0)]


def payload():
    """The buffer: [pos | nrm | uv | joints u8x4 | weights f32x4 | ibm | idx u16]."""
    blob = b"".join(struct.pack("<3f", *v) for v in VERTS)
    blob += b"".join(struct.pack("<3f", *NORMAL) for _ in VERTS)
    blob += b"".join(struct.pack("<2f", *uv) for uv in UVS)
    blob += b"".join(struct.pack("<4B", *j) for j in JOINTS_OLD)
    blob += b"".join(struct.pack("<4f", *w) for w in WEIGHTS)
    blob += b"".join(struct.pack("<16f", *m) for m in IBMS)
    blob += b"".join(struct.pack("<3H", *t) for t in TRIS)
    return blob


def gltf_json(embedded):
    n = len(VERTS)
    pos_b, nrm_b, uv_b = n * 12, n * 12, n * 8
    jnt_b, wgt_b, ibm_b = n * 4, n * 16, len(IBMS) * 64
    idx_b = len(TRIS) * 6
    offs = [0, pos_b, pos_b + nrm_b, pos_b + nrm_b + uv_b,
            pos_b + nrm_b + uv_b + jnt_b, pos_b + nrm_b + uv_b + jnt_b + wgt_b,
            pos_b + nrm_b + uv_b + jnt_b + wgt_b + ibm_b]
    lens = [pos_b, nrm_b, uv_b, jnt_b, wgt_b, ibm_b, idx_b]
    views = [{"buffer": 0, "byteOffset": o, "byteLength": l} for o, l in zip(offs, lens)]
    accs = [
        {"bufferView": 0, "componentType": 5126, "count": n, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5126, "count": n, "type": "VEC3"},
        {"bufferView": 2, "componentType": 5126, "count": n, "type": "VEC2"},
        {"bufferView": 3, "componentType": 5121, "count": n, "type": "VEC4"},
        {"bufferView": 4, "componentType": 5126, "count": n, "type": "VEC4"},
        {"bufferView": 5, "componentType": 5126, "count": len(IBMS), "type": "MAT4"},
        {"bufferView": 6, "componentType": 5123, "count": len(TRIS) * 3, "type": "SCALAR"},
    ]
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v61_fixture_skinrig.py"},
        "scene": 0,
        "scenes": [{"nodes": [0, 3]}],
        "nodes": NODES,
        "skins": [{"joints": SKIN_JOINTS, "skeleton": 0, "inverseBindMatrices": 5}],
        "buffers": [
            (
                {
                    "byteLength": offs[-1] + idx_b,
                    "uri": "data:application/octet-stream;base64,"
                    + base64.b64encode(payload()).decode(),
                }
                if embedded
                else {"byteLength": offs[-1] + idx_b}
            )
        ],
        "bufferViews": views,
        "accessors": accs,
        "meshes": [
            {
                "skin": 0,
                "primitives": [
                    {
                        "mode": 4,
                        "attributes": {
                            "POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2,
                            "JOINTS_0": 3, "WEIGHTS_0": 4,
                        },
                        "indices": 6,
                    }
                ],
            }
        ],
    }
    return json.dumps(doc, separators=(",", ":"), sort_keys=True)


def write_gltf(path):
    with open(path, "w") as f:
        f.write(gltf_json(embedded=True) + "\n")


def write_glb(path):
    js = gltf_json(embedded=False).encode()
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


CART = """// rigskin.lila — the v61 skinned-FGM1 sidecar cart. The forge run over
// this cart + assets.lilaforge seals game.lilapak: MESH#0 (the bind-pose
// strip, the standing FGM1 contract) + RIG1#0 (the rig: 3 parents-first
// joints, column-major IBMs, rest TRS, 8 influence rows in packed order).
// The cart itself stays deliberately idle (the standing law: the cartridge
// is byte-identical with or without the forge run) — the pak is a sidecar
// consumed by scripts/rig_probe.c through the SDK's raw region API.
game { title: "v61 SKINRIG"  width: 96  height: 96  wrap: false }

global { ang: ang = 0 }

fn init() {
}

fn update() {
  ang += 13;
}

fn draw() {
}
"""

MAPPING = """# v61 skinned-FGM1 fixture mapping — the one-line door: a VALID skinned
# glTF through the FGM1 forge door. v47 fired here ("the FGM1 forge door
# imports STATIC meshes"); v61 lands BOTH halves: MESH#0 + RIG1#0, one
# ordinal, one sealed .lilapak. scripts/gen_v61_fixture_skinrig.py --check
# pins the regen byte-exact against the committed game.lilapak.
mesh Rig = rigstrip.glb
"""


def forge(cwd):
    return subprocess.run(
        [LILAC, "forge", "rigskin.lila", "--assets", "assets.lilaforge"],
        cwd=cwd, capture_output=True, text=True,
    )


def build_cart(cwd):
    return subprocess.run([LILAC, "build", "rigskin.lila"], cwd=cwd,
                          capture_output=True, text=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_skinrig)")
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
            write_gltf(os.path.join(gen, "rigstrip.gltf"))
            write_glb(os.path.join(gen, "rigstrip.glb"))
            with open(os.path.join(gen, "rigskin.lila"), "w") as f:
                f.write(CART)
            with open(os.path.join(gen, "assets.lilaforge"), "w") as f:
                f.write(MAPPING)
            for name in ("rigstrip.gltf", "rigstrip.glb", "rigskin.lila",
                         "assets.lilaforge"):
                a, b = os.path.join(gen, name), os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print("REGEN MISMATCH: %s != committed copy" % name)
                    ok = False
            # 2. the forge run is byte-exact against the committed outputs
            # (a plain COPY tree, no symlinks — the sandbox policy blocks
            # link creation; the mapping's paths are fixture-local)
            fx = os.path.join(td, "x")
            os.makedirs(fx, exist_ok=True)
            for name in ("rigskin.lila", "assets.lilaforge"):
                shutil.copy(os.path.join(out, name), os.path.join(fx, name))
            shutil.copy(os.path.join(gen, "rigstrip.glb"), os.path.join(fx, "rigstrip.glb"))
            r = forge(fx)
            if r.returncode != 0:
                print("FAIL: forge run: %s" % r.stderr[-500:])
                ok = False
            else:
                for name in ("game.forgepack", "game.lilapak", "game.lilamanifest"):
                    a, b = os.path.join(fx, name), os.path.join(out, name)
                    if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                        print("FAIL: committed %s drifted from the regen" % name)
                        ok = False
            # 3. THE TWO-CONTAINER PROOF: the pack forged from the .gltf is
            # byte-identical to the pack forged from the .glb (the v57/v59
            # discipline — one payload, two containers, one set of section
            # bytes). A second mapping that points at the .gltf twin.
            fx2 = os.path.join(td, "y")
            os.makedirs(fx2, exist_ok=True)
            shutil.copy(os.path.join(out, "rigskin.lila"), os.path.join(fx2, "rigskin.lila"))
            with open(os.path.join(fx2, "assets.lilaforge"), "w") as f:
                f.write(MAPPING.replace("rigstrip.glb", "rigstrip.gltf"))
            shutil.copy(os.path.join(gen, "rigstrip.gltf"), os.path.join(fx2, "rigstrip.gltf"))
            r2 = forge(fx2)
            if r2.returncode != 0:
                print("FAIL: .gltf forge run: %s" % r2.stderr[-500:])
                ok = False
            else:
                for name in ("game.forgepack", "game.lilapak"):
                    a, b = os.path.join(fx2, name), os.path.join(fx, name)
                    if not filecmp.cmp(a, b, shallow=False):
                        print("FAIL: TWO-CONTAINER drift in %s (.gltf vs .glb)" % name)
                        ok = False
        print("gen_v61_fixture_skinrig --check: %s" % ("PASS" if ok else "FAIL"))
        sys.exit(0 if ok else 1)

    # generate: write the sources + run the forge in the fixture dir
    os.makedirs(out, exist_ok=True)
    write_gltf(os.path.join(out, "rigstrip.gltf"))
    write_glb(os.path.join(out, "rigstrip.glb"))
    with open(os.path.join(out, "rigskin.lila"), "w") as f:
        f.write(CART)
    with open(os.path.join(out, "assets.lilaforge"), "w") as f:
        f.write(MAPPING)
    r = build_cart(out)
    if r.returncode != 0:
        print("FAIL: cart build: %s" % r.stderr[-500:])
        return 1
    r = forge(out)
    if r.returncode != 0:
        print("FAIL: forge run: %s" % r.stderr[-500:])
        return 1
    print(r.stdout)
    import hashlib
    for name in ("game.forgepack", "game.lilapak", "game.lilamanifest",
                 "rigskin.libyte"):
        p = os.path.join(out, name)
        if os.path.exists(p):
            print("%s  %s" % (hashlib.sha256(open(p, "rb").read()).hexdigest(), name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
