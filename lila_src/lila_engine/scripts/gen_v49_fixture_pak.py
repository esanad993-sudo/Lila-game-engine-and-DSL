#!/usr/bin/env python3
"""gen_v49_fixture_pak.py — the v49 .lilapak fixture generator (P26.1).

demo/forge_pak/:
  * beads.obj    — an 8x8-cell dyadic height field (cell 1/128, heights
                   (i*j)%7 / 256) small enough in world units that the
                   LOD ladder's first cluster merge stays inside the
                   desktop card's 4px budget — the committed mesh that
                   actually FORGES with LOD levels (the lattice is a
                   16-unit field: its first merge blows the budget, 0
                   LODs, also a legal, probe-checked expectation).
  * the forge run over pak_demo.lila + assets.lilaforge ->
                   game.lilapak (committed: LMAN + texture/atlas family +
                   MESH x2) + game.lilamanifest (committed lockfile).

--check: regenerate beads.obj + re-forge into a temp dir and prove the
committed .lilapak / .lilamanifest are byte-identical (regen-exact).
"""
import os, shutil, subprocess, sys, tempfile, hashlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "demo", "forge_pak")
LILAC = os.path.join(ROOT, "compiler", "target", "release", "lilac")

# the beads height field: 8x8 cells, dyadic coords only
# (i/128, j/128, ((i*j)%7)/256) — exactly representable in f32 AND in
# f64-text, so re-forging is byte-stable by construction.
N = 8


def gen_beads() -> bytes:
    out = []
    out.append("# beads.obj — the v49 pak fixture's LOD-carrying mesh")
    out.append("# 8x8-cell dyadic height field: cell 1/128, h = ((i*j)%7)/256")
    out.append("# small enough that the LOD ladder's first merge stays in budget")
    for j in range(N + 1):
        for i in range(N + 1):
            h = ((i * j) % 7) / 256.0
            out.append("v %.9f %.9f %.9f" % (i / 128.0, j / 128.0, h))
    # faces: two tris per cell, consistent winding (CCW from +Z)
    for j in range(N):
        for i in range(N):
            a = j * (N + 1) + i + 1
            b = a + 1
            c = a + (N + 1)
            d = c + 1
            out.append("f %d %d %d" % (a, c, b))
            out.append("f %d %d %d" % (b, c, d))
    return ("\n".join(out) + "\n").encode()


def sha(p: str) -> str:
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def main() -> int:
    check = "--check" in sys.argv
    beads = gen_beads()

    if check:
        # 1. the committed beads.obj is byte-identical to the generator
        committed = os.path.join(FIX, "beads.obj")
        if not os.path.exists(committed):
            print("FAIL: beads.obj missing (run without --check first)")
            return 1
        if open(committed, "rb").read() != beads:
            print("FAIL: committed beads.obj drifted from the generator")
            return 1
        # 2. the forge run is byte-exact against the committed outputs
        with tempfile.TemporaryDirectory() as tmp:
            # stage the SOURCE dir + the sibling forge_mesh/ (the lattice's
            # "../forge_mesh/lattice.gltf" resolves against it) — a plain
            # COPY tree, no symlinks (the sandbox policy blocks link
            # creation; the mapping stays byte-identical to the committed
            # one, so no path rewrite is needed or wanted)
            os.makedirs(os.path.join(tmp, "x"), exist_ok=True)
            src = os.path.join(tmp, "x", "pak_demo.lila")
            shutil.copy(os.path.join(FIX, "pak_demo.lila"), src)
            shutil.copy(os.path.join(FIX, "tex8.ppm"), os.path.join(tmp, "x", "tex8.ppm"))
            with open(os.path.join(tmp, "x", "beads.obj"), "wb") as f:
                f.write(beads)
            shutil.copy(os.path.join(FIX, "assets.lilaforge"),
                        os.path.join(tmp, "x", "assets.lilaforge"))
            shutil.copytree(os.path.join(os.path.dirname(FIX), "forge_mesh"),
                            os.path.join(tmp, "forge_mesh"))
            r = subprocess.run([LILAC, "forge", "pak_demo.lila", "--assets", "assets.lilaforge"],
                               cwd=os.path.join(tmp, "x"), capture_output=True, text=True)
            if r.returncode != 0:
                print("FAIL: forge run: %s" % r.stderr[-500:])
                return 1
            for name in ("game.lilapak", "game.lilamanifest"):
                a, b = os.path.join(tmp, "x", name), os.path.join(FIX, name)
                if not os.path.exists(b):
                    print("FAIL: committed %s missing" % name)
                    return 1
                if open(a, "rb").read() != open(b, "rb").read():
                    print("FAIL: %s drifted (regen %s vs committed %s)" % (name, sha(a), sha(b)))
                    return 1
        print("gen_v49_fixture_pak --check: PASS (beads.obj + game.lilapak + game.lilamanifest regen byte-exact)")
        return 0

    # generate mode: write beads.obj + forge in place
    with open(os.path.join(FIX, "beads.obj"), "wb") as f:
        f.write(beads)
    r = subprocess.run([LILAC, "forge", "pak_demo.lila", "--assets", "assets.lilaforge"],
                       cwd=FIX, capture_output=True, text=True)
    if r.returncode != 0:
        print("FAIL: forge run: %s" % r.stderr[-500:])
        return 1
    print(r.stdout[-600:])
    print("wrote beads.obj + re-forged game.lilapak/lilamanifest/forgepack")
    print("  lilapak sha256: %s" % sha(os.path.join(FIX, "game.lilapak")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
