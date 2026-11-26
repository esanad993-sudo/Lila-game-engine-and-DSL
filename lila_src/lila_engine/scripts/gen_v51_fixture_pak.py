#!/usr/bin/env python3
"""gen_v51_fixture_pak.py — the v51 .lilapak fixture generator (the pak's
textured + LOD consumer legs).

demo/forge_quilt/:
  * quilt.obj — a 16x16-cell dyadic height field (cell 1/256, heights
                ((i*j)%7)/256) with UVs (vt = (i/16, j/16)) mapping each
                cell onto texel (i//2, j//2) of the 8x8 four-quadrant
                art — cell centers land EXACTLY on texel centers, so a
                NEAREST sample is texel-exact and the two single-texel
                oddballs (10,255,0) at (0,0) and black at (0,4) pin the
                atlas-rect mapping (an off-by-one rect flips an oddball
                cell to its neighbor's solid color). 289 verts / 512
                tris -> ~8 meshlets -> a REAL LOD ladder (the v50 fixture
                could only validate + count its degenerate 1-level
                ladder; this one SELECTS between levels).
  * the forge run over quilt.lila + assets.lilaforge (the mesh bound
                `tex #tex0`) -> game.lilapak (committed) — the manifest's
                mesh render block carries {"kind":"mesh","tex":0}, the
                binding the host pairs with the ATLS rect.

--check: regenerate quilt.obj + re-forge into a temp dir and prove the
committed .lilapak / .lilamanifest are byte-identical (regen-exact).
"""
import os, shutil, subprocess, sys, tempfile, hashlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "demo", "forge_quilt")
LILAC = os.path.join(ROOT, "compiler", "target", "release", "lilac")

# the quilt height field: 16x16 cells, dyadic coords only
# (i/256, j/256, ((i*j)%7)/256) — exactly representable in f32 AND in
# 9-decimal text, so re-forging is byte-stable by construction.
N = 16


def gen_quilt() -> bytes:
    out = []
    out.append("# quilt.obj — the v51 pak fixture's textured + LOD mesh")
    out.append("# 16x16-cell dyadic height field: cell 1/256, h = ((i*j)%7)/256")
    out.append("# UVs (i/16, j/16): each cell maps onto texel (i//2, j//2) of the")
    out.append("# 8x8 four-quadrant art — cell centers are texel centers exactly")
    for j in range(N + 1):
        for i in range(N + 1):
            h = ((i * j) % 7) / 256.0
            out.append("v %.9f %.9f %.9f" % (i / 256.0, j / 256.0, h))
    for j in range(N + 1):
        for i in range(N + 1):
            out.append("vt %.9f %.9f" % (i / 16.0, j / 16.0))
    # faces: two tris per cell, consistent winding (CCW from +Z), shared
    # uv per corner (grid vertex k has uv k — no split corners needed)
    for j in range(N):
        for i in range(N):
            a = j * (N + 1) + i + 1
            b = a + 1
            c = a + (N + 1)
            d = c + 1
            out.append("f %d/%d %d/%d %d/%d" % (a, a, c, c, b, b))
            out.append("f %d/%d %d/%d %d/%d" % (b, b, c, c, d, d))
    return ("\n".join(out) + "\n").encode()


def sha(p: str) -> str:
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def main() -> int:
    check = "--check" in sys.argv
    quilt = gen_quilt()

    if check:
        # 1. the committed quilt.obj is byte-identical to the generator
        committed = os.path.join(FIX, "quilt.obj")
        if not os.path.exists(committed):
            print("FAIL: quilt.obj missing (run without --check first)")
            return 1
        if open(committed, "rb").read() != quilt:
            print("FAIL: committed quilt.obj drifted from the generator")
            return 1
        # 2. the forge run is byte-exact against the committed outputs
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, "x"), exist_ok=True)
            shutil.copy(os.path.join(FIX, "quilt.lila"), os.path.join(tmp, "x", "quilt.lila"))
            shutil.copy(os.path.join(FIX, "tex8.ppm"), os.path.join(tmp, "x", "tex8.ppm"))
            shutil.copy(os.path.join(FIX, "assets.lilaforge"),
                        os.path.join(tmp, "x", "assets.lilaforge"))
            with open(os.path.join(tmp, "x", "quilt.obj"), "wb") as f:
                f.write(quilt)
            r = subprocess.run([LILAC, "forge", "quilt.lila", "--assets", "assets.lilaforge"],
                               cwd=os.path.join(tmp, "x"), capture_output=True, text=True)
            if r.returncode != 0:
                print("FAIL: forge run: %s" % r.stderr[-500:])
                return 1
            for name in ("game.lilapak", "game.lilamanifest"):
                a = os.path.join(tmp, "x", name)
                b = os.path.join(FIX, name)
                if not os.path.exists(b) or open(a, "rb").read() != open(b, "rb").read():
                    print("FAIL: committed %s drifted from the regen" % name)
                    return 1
        print("gen_v51_fixture_pak --check: PASS (quilt.obj + game.lilapak + "
              "game.lilamanifest regen byte-exact)")
        return 0

    # generate: write the sources + run the forge in the fixture dir
    os.makedirs(FIX, exist_ok=True)
    with open(os.path.join(FIX, "quilt.obj"), "wb") as f:
        f.write(quilt)
    src_tex = os.path.join(ROOT, "demo", "forge_pak", "tex8.ppm")
    if not os.path.exists(src_tex):
        print("FAIL: tex8.ppm source missing (%s)" % src_tex)
        return 1
    shutil.copy(src_tex, os.path.join(FIX, "tex8.ppm"))
    cart = os.path.join(FIX, "quilt.lila")
    if not os.path.exists(cart):
        print("FAIL: quilt.lila missing (write the cart first)")
        return 1
    assets = os.path.join(FIX, "assets.lilaforge")
    if not os.path.exists(assets):
        print("FAIL: assets.lilaforge missing (write the mapping first)")
        return 1
    # the cart builds first (the forge needs the .libyte)
    r = subprocess.run([LILAC, "build", "quilt.lila"], cwd=FIX,
                       capture_output=True, text=True)
    if r.returncode != 0:
        print("FAIL: cart build: %s" % r.stderr[-500:])
        return 1
    r = subprocess.run([LILAC, "forge", "quilt.lila", "--assets", "assets.lilaforge"],
                       cwd=FIX, capture_output=True, text=True)
    if r.returncode != 0:
        print("FAIL: forge run: %s" % r.stderr[-500:])
        return 1
    print(r.stdout)
    for name in ("game.lilapak", "game.lilamanifest", "quilt.libyte"):
        p = os.path.join(FIX, name)
        print("%s  %s" % (sha(p), name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
