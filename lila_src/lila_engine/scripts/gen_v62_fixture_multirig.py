#!/usr/bin/env python3
"""gen_v62_fixture_multirig.py — the v62 multi-mesh SKINNED selection fixture.

THE RUNG (the consumer-surface backlog's head after v61): the per-mesh
skin — the mesh's own `skin` member resolves ITS skin, so a MULTI-skin
file is legal exactly through the #mesh-name selection the door already
speaks (v58/v59). The v47-v61 ONE-skin-per-file cap and the "only skin 0"
pin retire; the skin index is RESOLUTION-only (never in the landed
bytes); a skinless mesh in a multi-mesh file that carries skins is a
deliberate STATIC prop (the mixed-file law — a note, not a fire; the
single-mesh lost-binding class keeps its fire).

demo/forge_multirig/:
  * multirig.gltf / multirig.glb — ONE file, THREE meshes, TWO skins:
      - 'arm' (mesh 0) rigs skin 1 (si != 0 — the retired "only skin 0"
        pin): the v61 3-joint CHAIN with the deliberately NOT
        parents-first joints listing [2, 0, 1] (the 3-cycle that caught
        the v61 IBM bug, now pinned through the SELECTION door), 8
        verts / 6 tris, all-even coordinates, rigid binds (cell 256),
        halves, thirds (the residual absorption [84, 84, 88]), the same
        influence SET in a different slot order — the v61 discipline
        verbatim.
      - 'leg' (mesh 1) rigs skin 0: ONE joint (node 'foot'), 6 verts /
        4 tris, rigid binds, all-even coordinates — a genuinely
        DIFFERENT rig shape (1 joint vs 3) proving the per-mesh
        resolution independence.
      - 'prop' (mesh 2) declares NO skin: the static quad — the
        mixed-file law's subject.
  * arm_alone.gltf — the ALONE twin: the same buffer (the leg/prop
    bytes sit unaccessed — legal glTF, the v58 discipline), the meshes
    array carries 'arm' alone, the skins array carries the arm's skin
    RENUMBERED to index 0. THE SELECTION-IS-A-VIEW LAW at the rig level:
    `#arm` from the multi file lands the byte-IDENTICAL MESH region AND
    RIG1 region to the mesh exported alone — the skin INDEX is not in
    the bytes.
  * multirigpak.lila + assets.lilaforge — the sidecar cart (the standing
    law: byte-identical with or without the forge run) + the TWO-LINE
    mapping `mesh Arm = multirig.glb#arm` + `mesh Leg = multirig.glb#leg`.
  * the forge run -> game.forgepack + game.lilapak + game.lilamanifest
    (FOUR sections: MESH#0 + RIG1#0 + MESH#1 + RIG1#1 — two rigs, one
    file, one sealed pak; committed; regen byte-exact via --check).

--check: regenerate the sources + re-forge into temp dirs and prove the
committed outputs byte-identical, PLUS (1) the TWO-CONTAINER proof (the
pack forged from multirig.gltf == the pack forged from multirig.glb),
(2) the SELECTION-IS-A-VIEW proof at the RIG1 level (the #arm MESH+RIG1
regions == arm_alone's, byte-for-byte), and (3) the MIXED-FILE gate (a
#prop forge carries the note and lands ZERO RIG1 sections).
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
FIX = os.path.join(ROOT, "demo", "forge_multirig")
LILAC = os.path.join(ROOT, "compiler", "target", "release", "lilac")

NORMAL = (0.0, 0.0, 1.0)

# ---- the node forest: the arm's 3-joint chain (root -> mid -> tip) +
# the leg's single joint (foot) + the three mesh-instantiating nodes ----
NODES = [
    {"name": "root", "translation": [0.0, 0.0, 0.0], "children": [1]},
    {"name": "mid", "translation": [2.0, 0.0, 0.0], "children": [2]},
    {"name": "tip", "translation": [0.0, 2.0, 0.0]},
    {"name": "foot", "translation": [0.0, 0.0, 4.0]},
    {"name": "armStrip", "mesh": 0},
    {"name": "legStrip", "mesh": 1},
    {"name": "propNode", "mesh": 2},
]
# skin 1 (the arm's): the v61 3-cycle listing — slot0=node2 (tip),
# slot1=node0 (root), slot2=node1 (mid); the importer's parents-first
# reorder + joint_remap get exercised through the SELECTION door now.
ARM_SKIN_JOINTS = [2, 0, 1]
# skin 0 (the leg's): one joint — node 3 (foot).
LEG_SKIN_JOINTS = [3]

# ---- the arm strip: 8 verts / 6 tris (the v61 discipline verbatim) ----
ARM_VERTS = [
    (0, 0, 0),
    (4, 0, 0),
    (8, 0, 0),
    (0, 4, 0),
    (4, 4, 0),
    (8, 4, 0),
    (2, 8, 0),
    (6, 8, 0),
]
ARM_UVS = [
    (0.0, 0.0), (0.5, 0.0), (1.0, 0.0),
    (0.0, 0.5), (0.5, 0.5), (1.0, 0.5),
    (0.25, 1.0), (0.75, 1.0),
]
ARM_TRIS = [
    (0, 1, 3), (1, 4, 3),
    (1, 2, 4), (2, 5, 4),
    (3, 4, 6), (4, 7, 6),
]
ARM_JOINTS_OLD = [
    (1, 0, 0, 0),   # v0: node0 rigid
    (1, 2, 0, 0),   # v1: node0+node1 halves
    (1, 2, 0, 0),   # v2: node0/node1/node2 thirds (slots 1,2,0)
    (0, 1, 2, 0),   # v3: node2/node0/node1 (the same set, other order)
    (2, 0, 0, 0),   # v4: node1+node2 halves
    (0, 0, 0, 0),   # v5: node2 rigid
    (1, 0, 0, 0),   # v6: node0@0.25 + node2@0.75
    (2, 0, 0, 0),   # v7: node1 rigid
]
ARM_WEIGHTS = [
    (1.0, 0.0, 0.0, 0.0),
    (0.5, 0.5, 0.0, 0.0),
    (0.33, 0.33, 0.34, 0.0),
    (0.34, 0.33, 0.33, 0.0),
    (0.5, 0.5, 0.0, 0.0),
    (1.0, 0.0, 0.0, 0.0),
    (0.25, 0.75, 0.0, 0.0),
    (1.0, 0.0, 0.0, 0.0),
]
IDENT = (1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0)


def ibm(tx, ty, tz):
    m = list(IDENT)
    m[12], m[13], m[14] = float(tx), float(ty), float(tz)
    return tuple(m)


# old slot0 = node2 (tip): bind at (2,2) -> translate(-2,-2,0)
# old slot1 = node0 (root): identity
# old slot2 = node1 (mid): bind at (2,0) -> translate(-2,0,0)
ARM_IBMS = [ibm(-2, -2, 0), ibm(0, 0, 0), ibm(-2, 0, 0)]

# ---- the leg strip: 6 verts / 4 tris, rigid on the foot ----
LEG_VERTS = [
    (0, 0, 4),
    (4, 0, 4),
    (8, 0, 4),
    (0, 4, 4),
    (4, 4, 4),
    (2, 8, 4),
]
LEG_UVS = [
    (0.0, 0.0), (0.5, 0.0), (1.0, 0.0),
    (0.0, 0.5), (0.5, 0.5), (0.25, 1.0),
]
LEG_TRIS = [
    (0, 1, 3), (1, 4, 3),
    (1, 2, 4), (2, 5, 4),
]
LEG_JOINTS = [(0, 0, 0, 0)] * 6   # rigid on skin 0's slot 0 (the foot)
LEG_WEIGHTS = [(1.0, 0.0, 0.0, 0.0)] * 6
# the leg's IBM: the foot sits at (0,0,4); the bind folds the z=4 plane
# back to the joint's origin — a DISTINCT translation matrix (never the
# identity, never the arm's binds: the content pin for WHICH skin landed)
LEG_IBMS = [ibm(0, 0, -4)]

# ---- the prop quad: 4 verts / 2 tris, static (no skin member) ----
PROP_VERTS = [
    (0, 0, 8),
    (8, 0, 8),
    (8, 8, 8),
    (0, 8, 8),
]
PROP_UVS = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)]
PROP_TRIS = [(0, 1, 2), (0, 2, 3)]


def payload():
    """[arm pos|nrm|uv|jnt|wgt|ibm|idx | leg pos|nrm|uv|jnt|wgt|ibm|idx | prop pos|nrm|uv|idx]."""
    blob = b"".join(struct.pack("<3f", *v) for v in ARM_VERTS)
    blob += b"".join(struct.pack("<3f", *NORMAL) for _ in ARM_VERTS)
    blob += b"".join(struct.pack("<2f", *uv) for uv in ARM_UVS)
    blob += b"".join(struct.pack("<4B", *j) for j in ARM_JOINTS_OLD)
    blob += b"".join(struct.pack("<4f", *w) for w in ARM_WEIGHTS)
    blob += b"".join(struct.pack("<16f", *m) for m in ARM_IBMS)
    blob += b"".join(struct.pack("<3H", *t) for t in ARM_TRIS)
    blob += b"".join(struct.pack("<3f", *v) for v in LEG_VERTS)
    blob += b"".join(struct.pack("<3f", *NORMAL) for _ in LEG_VERTS)
    blob += b"".join(struct.pack("<2f", *uv) for uv in LEG_UVS)
    blob += b"".join(struct.pack("<4B", *j) for j in LEG_JOINTS)
    blob += b"".join(struct.pack("<4f", *w) for w in LEG_WEIGHTS)
    blob += b"".join(struct.pack("<16f", *m) for m in LEG_IBMS)
    blob += b"".join(struct.pack("<3H", *t) for t in LEG_TRIS)
    blob += b"".join(struct.pack("<3f", *v) for v in PROP_VERTS)
    blob += b"".join(struct.pack("<3f", *NORMAL) for _ in PROP_VERTS)
    blob += b"".join(struct.pack("<2f", *uv) for uv in PROP_UVS)
    blob += b"".join(struct.pack("<3H", *t) for t in PROP_TRIS)
    return blob


def _views_accessors():
    """The shared views/accessors tables (identical in every container)."""
    na, nl, np_ = len(ARM_VERTS), len(LEG_VERTS), len(PROP_VERTS)
    blocks = [
        (na * 12, 5126, na, "VEC3"),    # 0 arm POSITION
        (na * 12, 5126, na, "VEC3"),    # 1 arm NORMAL
        (na * 8, 5126, na, "VEC2"),     # 2 arm TEXCOORD_0
        (na * 4, 5121, na, "VEC4"),     # 3 arm JOINTS_0
        (na * 16, 5126, na, "VEC4"),    # 4 arm WEIGHTS_0
        (len(ARM_IBMS) * 64, 5126, len(ARM_IBMS), "MAT4"),  # 5 arm IBM
        (len(ARM_TRIS) * 6, 5123, len(ARM_TRIS) * 3, "SCALAR"),  # 6 arm idx
        (nl * 12, 5126, nl, "VEC3"),    # 7 leg POSITION
        (nl * 12, 5126, nl, "VEC3"),    # 8 leg NORMAL
        (nl * 8, 5126, nl, "VEC2"),     # 9 leg TEXCOORD_0
        (nl * 4, 5121, nl, "VEC4"),     # 10 leg JOINTS_0
        (nl * 16, 5126, nl, "VEC4"),    # 11 leg WEIGHTS_0
        (len(LEG_IBMS) * 64, 5126, len(LEG_IBMS), "MAT4"),  # 12 leg IBM
        (len(LEG_TRIS) * 6, 5123, len(LEG_TRIS) * 3, "SCALAR"),  # 13 leg idx
        (np_ * 12, 5126, np_, "VEC3"),  # 14 prop POSITION
        (np_ * 12, 5126, np_, "VEC3"),  # 15 prop NORMAL
        (np_ * 8, 5126, np_, "VEC2"),   # 16 prop TEXCOORD_0
        (len(PROP_TRIS) * 6, 5123, len(PROP_TRIS) * 3, "SCALAR"),  # 17 prop idx
    ]
    off = 0
    views = []
    accs = []
    for i, (ln, ct, ct_count, ty) in enumerate(blocks):
        views.append({"buffer": 0, "byteOffset": off, "byteLength": ln})
        accs.append({"bufferView": i, "componentType": ct, "count": ct_count, "type": ty})
        off += ln
    return views, accs, off


def multirig_json(embedded):
    views, accs, total = _views_accessors()
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v62_fixture_multirig.py"},
        "scene": 0,
        "scenes": [{"nodes": [0, 3, 4, 5, 6]}],
        "nodes": NODES,
        # skin 0 = the leg's (ONE joint); skin 1 = the arm's (the 3-cycle).
        # 'arm' declares skin 1 (si != 0 — the retired pin); 'leg' declares
        # skin 0; 'prop' declares none (the mixed-file law).
        "skins": [
            {"joints": LEG_SKIN_JOINTS, "skeleton": 3, "inverseBindMatrices": 12},
            {"joints": ARM_SKIN_JOINTS, "skeleton": 0, "inverseBindMatrices": 5},
        ],
        "buffers": [
            (
                {
                    "byteLength": total,
                    "uri": "data:application/octet-stream;base64,"
                    + base64.b64encode(payload()).decode(),
                }
                if embedded
                else {"byteLength": total}
            )
        ],
        "bufferViews": views,
        "accessors": accs,
        "meshes": [
            {
                "name": "arm",
                "skin": 1,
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
            },
            {
                "name": "leg",
                "skin": 0,
                "primitives": [
                    {
                        "mode": 4,
                        "attributes": {
                            "POSITION": 7, "NORMAL": 8, "TEXCOORD_0": 9,
                            "JOINTS_0": 10, "WEIGHTS_0": 11,
                        },
                        "indices": 13,
                    }
                ],
            },
            {
                "name": "prop",
                "primitives": [
                    {
                        "mode": 4,
                        "attributes": {
                            "POSITION": 14, "NORMAL": 15, "TEXCOORD_0": 16,
                        },
                        "indices": 17,
                    }
                ],
            },
        ],
    }
    return json.dumps(doc, separators=(",", ":"), sort_keys=True)


def arm_alone_json():
    """The ALONE twin: the same buffer (leg/prop bytes unaccessed — legal
    glTF, the v58 discipline), the arm mesh alone, the arm's skin
    RENUMBERED to index 0. The skin INDEX is resolution-only: the #arm
    selection from the multi file must land byte-identical sections."""
    views, accs, total = _views_accessors()
    doc = {
        "asset": {"version": "2.0", "generator": "lila gen_v62_fixture_multirig.py"},
        "scene": 0,
        "scenes": [{"nodes": [0, 4]}],
        "nodes": [n for i, n in enumerate(NODES) if i in (0, 1, 2, 4)],
        "skins": [
            {"joints": ARM_SKIN_JOINTS, "skeleton": 0, "inverseBindMatrices": 5},
        ],
        "buffers": [
            {
                "byteLength": total,
                "uri": "data:application/octet-stream;base64,"
                + base64.b64encode(payload()).decode(),
            }
        ],
        "bufferViews": views,
        "accessors": accs,
        "meshes": [
            {
                "name": "arm",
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
            },
        ],
    }
    return json.dumps(doc, separators=(",", ":"), sort_keys=True)


def write_multirig_gltf(path):
    with open(path, "w") as f:
        f.write(multirig_json(embedded=True) + "\n")


def write_multirig_glb(path):
    js = multirig_json(embedded=False).encode()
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


def write_arm_alone(path):
    with open(path, "w") as f:
        f.write(arm_alone_json() + "\n")


CART = """// multirigpak.lila — the v62 multi-mesh SKINNED selection sidecar cart.
// The forge run over this cart + assets.lilaforge seals game.lilapak:
// MESH#0 + RIG1#0 (the arm's rig) + MESH#1 + RIG1#1 (the leg's rig) —
// TWO rigs from ONE glTF, each #mesh-name selection resolving its OWN
// skin (the per-mesh skin law). The cart itself stays deliberately idle
// (the standing law: the cartridge is byte-identical with or without the
// forge run) — the pak is a sidecar consumed through the SDK's raw
// region API.
game { title: "v62 MULTIRIG"  width: 96  height: 96  wrap: false }

global { ang: ang = 0 }

fn init() {
}

fn update() {
  ang += 13;
}

fn draw() {
}
"""

MAPPING = """# v62 multi-mesh SKINNED selection fixture mapping — TWO lines, ONE file:
# 'arm' rigs skin 1 (si != 0), 'leg' rigs skin 0 — the per-mesh skin law.
# v61 fired here ("2 skins in one file"); v62 lands BOTH rigs, one
# ordinal pair each. scripts/gen_v62_fixture_multirig.py --check pins the
# regen byte-exact against the committed game.lilapak (and the
# selection-is-a-view + two-container + mixed-file proofs).
mesh Arm = multirig.glb#arm
mesh Leg = multirig.glb#leg
"""


def forge(cwd):
    return subprocess.run(
        [LILAC, "forge", "multirigpak.lila", "--assets", "assets.lilaforge"],
        cwd=cwd, capture_output=True, text=True,
    )


def build_cart(cwd):
    return subprocess.run([LILAC, "build", "multirigpak.lila"], cwd=cwd,
                          capture_output=True, text=True)


def sections(forgepack_path):
    """The FGP1 section table: [(tag, index, payload_bytes), ...]."""
    b = open(forgepack_path, "rb").read()
    if b[:4] != b"FGP1":
        raise AssertionError("not a forgepack: %r" % b[:4])
    n = struct.unpack("<I", b[4:8])[0]
    out = []
    off = 8 + n * 12
    for i in range(n):
        e = 8 + i * 12
        tag = b[e:e + 4]
        idx = struct.unpack("<I", b[e + 4:e + 8])[0]
        ln = struct.unpack("<I", b[e + 8:e + 12])[0]
        out.append((tag, idx, b[off:off + ln]))
        off += ln
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None, help="output dir (default: demo/forge_multirig)")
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
            write_multirig_gltf(os.path.join(gen, "multirig.gltf"))
            write_multirig_glb(os.path.join(gen, "multirig.glb"))
            write_arm_alone(os.path.join(gen, "arm_alone.gltf"))
            with open(os.path.join(gen, "multirigpak.lila"), "w") as f:
                f.write(CART)
            with open(os.path.join(gen, "assets.lilaforge"), "w") as f:
                f.write(MAPPING)
            for name in ("multirig.gltf", "multirig.glb", "arm_alone.gltf",
                         "multirigpak.lila", "assets.lilaforge"):
                a, b = os.path.join(gen, name), os.path.join(out, name)
                if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
                    print("REGEN MISMATCH: %s != committed copy" % name)
                    ok = False
            # 2. the forge run is byte-exact against the committed outputs
            fx = os.path.join(td, "x")
            os.makedirs(fx, exist_ok=True)
            for name in ("multirigpak.lila", "assets.lilaforge"):
                shutil.copy(os.path.join(out, name), os.path.join(fx, name))
            shutil.copy(os.path.join(gen, "multirig.glb"), os.path.join(fx, "multirig.glb"))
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
                # the FOUR-section shape: MESH#0 + RIG1#0 + MESH#1 + RIG1#1
                secs = sections(os.path.join(fx, "game.forgepack"))
                shape = [(s[0].decode(), s[1]) for s in secs]
                if shape != [("MESH", 0), ("RIG1", 0), ("MESH", 1), ("RIG1", 1)]:
                    print("FAIL: the section table must be MESH#0+RIG1#0+MESH#1+RIG1#1, got %s" % shape)
                    ok = False
                # the two rigs are GENUINELY different (3 joints vs 1):
                # RIG1#0 chassis 3x(4+64+12+16)B vs RIG1#1 1x(...)
                r0 = secs[1][2]
                r1 = secs[3][2]
                j0 = struct.unpack("<I", r0[4:8])[0]
                j1 = struct.unpack("<I", r1[4:8])[0]
                if (j0, j1) != (3, 1):
                    print("FAIL: joint counts must be arm=3, leg=1, got %s" % ((j0, j1),))
                    ok = False
            # 3. THE TWO-CONTAINER PROOF: the pack forged from the .gltf is
            # byte-identical to the pack forged from the .glb
            fx2 = os.path.join(td, "y")
            os.makedirs(fx2, exist_ok=True)
            shutil.copy(os.path.join(out, "multirigpak.lila"), os.path.join(fx2, "multirigpak.lila"))
            with open(os.path.join(fx2, "assets.lilaforge"), "w") as f:
                f.write(MAPPING.replace("multirig.glb", "multirig.gltf"))
            shutil.copy(os.path.join(gen, "multirig.gltf"), os.path.join(fx2, "multirig.gltf"))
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
            # 4. THE SELECTION-IS-A-VIEW PROOF at the RIG level: #arm from
            # the multi file == the arm exported alone — the MESH region
            # AND the RIG1 region, byte-for-byte (the skin INDEX is not in
            # the bytes; the alone twin's skin is renumbered to 0)
            fx3 = os.path.join(td, "alone")
            os.makedirs(fx3, exist_ok=True)
            shutil.copy(os.path.join(out, "multirigpak.lila"), os.path.join(fx3, "multirigpak.lila"))
            with open(os.path.join(fx3, "assets.lilaforge"), "w") as f:
                f.write("mesh Arm = arm_alone.gltf\n")
            shutil.copy(os.path.join(gen, "arm_alone.gltf"), os.path.join(fx3, "arm_alone.gltf"))
            r3 = forge(fx3)
            if r3.returncode != 0:
                print("FAIL: alone forge run: %s" % r3.stderr[-500:])
                ok = False
            else:
                multi_secs = sections(os.path.join(fx, "game.forgepack"))
                alone_secs = sections(os.path.join(fx3, "game.forgepack"))
                if len(alone_secs) != 2:
                    print("FAIL: the alone pack must carry MESH#0 + RIG1#0 only, got %s"
                          % [(s[0].decode(), s[1]) for s in alone_secs])
                    ok = False
                else:
                    if multi_secs[0][2] != alone_secs[0][2]:
                        print("FAIL: the #arm MESH region != arm_alone's MESH region")
                        ok = False
                    if multi_secs[1][2] != alone_secs[1][2]:
                        print("FAIL: the #arm RIG1 region != arm_alone's RIG1 region (the skin index must not be in the bytes)")
                        ok = False
            # 5. THE MIXED-FILE LAW: a #prop forge carries the note and
            # lands ZERO RIG1 sections
            fx4 = os.path.join(td, "prop")
            os.makedirs(fx4, exist_ok=True)
            shutil.copy(os.path.join(out, "multirigpak.lila"), os.path.join(fx4, "multirigpak.lila"))
            with open(os.path.join(fx4, "assets.lilaforge"), "w") as f:
                f.write("mesh Prop = multirig.glb#prop\n")
            shutil.copy(os.path.join(gen, "multirig.glb"), os.path.join(fx4, "multirig.glb"))
            r4 = forge(fx4)
            if r4.returncode != 0:
                print("FAIL: prop forge run: %s" % r4.stderr[-500:])
                ok = False
            else:
                if "landing STATIC (the mixed-file law" not in (r4.stdout + r4.stderr):
                    print("FAIL: the #prop forge must carry the mixed-file note")
                    ok = False
                prop_secs = sections(os.path.join(fx4, "game.forgepack"))
                shape = [(s[0].decode(), s[1]) for s in prop_secs]
                if shape != [("MESH", 0)]:
                    print("FAIL: the #prop pack must carry ONE MESH section and no RIG1, got %s" % shape)
                    ok = False
        print("gen_v62_fixture_multirig --check: %s" % ("PASS" if ok else "FAIL"))
        sys.exit(0 if ok else 1)

    # generate: write the sources + run the forge in the fixture dir
    os.makedirs(out, exist_ok=True)
    write_multirig_gltf(os.path.join(out, "multirig.gltf"))
    write_multirig_glb(os.path.join(out, "multirig.glb"))
    write_arm_alone(os.path.join(out, "arm_alone.gltf"))
    with open(os.path.join(out, "multirigpak.lila"), "w") as f:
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
                 "multirigpak.libyte"):
        p = os.path.join(out, name)
        if os.path.exists(p):
            print("%s  %s" % (hashlib.sha256(open(p, "rb").read()).hexdigest(), name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
