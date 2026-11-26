#!/usr/bin/env python3
"""gen_v42_fixture_ppms.py — the v42 PGX fixture PPMs (demo/forge_pgx/).

Three flat-color sprites, each hand-designed so FORGE's PGX decision FIRES
(the rect cover must beat the strongest palette encode — the decision at
texture.rs:459-476 — so every image keeps <= 3 exact colors and a rect
count the greedy cover keeps small):

  ship.ppm    16x16 — the 1:1 mapping sprite: a full-bleed hull with a
              full-width stripe (rows 7..9) and one cut corner (the bg
              notch [12,16)x[0,4)). Declared poly bbox == 16x16 local px,
              so mapx(x) = bx0 + x exactly (no rounding classes here —
              this leg carries the blend/composition classes). The
              full-bleed design keeps the greedy cover at 5 rects (a
              framed layout costs 9+ and LOSES the byte contest: the
              2bpp palette encode of a 16x16 is only 80B).
  half.ppm    16x16 — the HALF-SCALE mapping sprite: declared bbox 8x8,
              so mapx(x) = bx0 + round(x/2) — the rust_round (half away
              from zero) discrimination lives on the NEGATIVE-side odd
              image columns (x in {3, 5}: rust maps them to 1-px bands,
              JS Math.round collapses them to zero width). Two 1-px
              stripes at x=3 and x=5 carry distinct colors.
  addcross.ppm 16x16 — the additive sprite (declared add:true): a
              full-bleed cross color with two corner notches in two
              other colors (a third color is REQUIRED — a 2-color image
              loses the byte contest to the 1bpp palette encode at 44B;
              a framed cross layout costs 15 rects and loses too).

All colors opaque (PPM has no alpha channel): the coverage classes ride
the instance TINT (a = chan_mul(255, tint_a) — 254/127/0), exactly the
v40 Add-leg doctrine. The palette-alpha class (mid-alpha PGX palette
entries, alpha-0 no-quad regions) needs an alpha-carrying source (QOI)
and is deliberately NOT claimed by this leg.
"""
import os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "..", "demo", "forge_pgx")

HULL = (0x66, 0xCC, 0xFF)
STRIPE = (0xFF, 0xD7, 0x00)
DARK = (0x20, 0x2C, 0x20)
NOTCH = (0xB0, 0x30, 0x30)
HBG = (0x44, 0x55, 0x66)
HS1 = (0xFF, 0x40, 0x40)
HS2 = (0x00, 0xCC, 0x88)
CROSS = (0x30, 0x60, 0x90)
DOT = (0x90, 0x40, 0xB0)


def write_ppm(name, w, h, fn):
    rows = bytearray()
    for y in range(h):
        for x in range(w):
            rows += bytes(fn(x, y))
    with open(os.path.join(OUT, name), "wb") as f:
        f.write(b"P6\n%d %d\n255\n" % (w, h))
        f.write(bytes(rows))
    print(f"  {name}: {w}x{h}")


def main():
    os.makedirs(OUT, exist_ok=True)
    print("v42 PGX fixtures -> demo/forge_pgx/:")

    # ship 16x16: full-bleed hull, full-width stripe rows 7..9, bg notch
    # top-right [12,16)x[0,4) -> cover = 3 hull + 1 stripe + 1 notch = 5 rects
    def ship(x, y):
        if 7 <= y < 9:
            return STRIPE
        if x >= 12 and y < 4:
            return DARK
        return HULL
    write_ppm("ship.ppm", 16, 16, ship)

    # half 16x16: two 1-px stripes at x=3 (HS1) and x=5 (HS2), full height
    def half(x, y):
        if x == 3:
            return HS1
        if x == 5:
            return HS2
        return HBG
    write_ppm("half.ppm", 16, 16, half)

    # addcross 16x16: full-bleed CROSS with corner notches [0,4)x[0,4)
    # (DARK) and [12,16)x[12,16) (DOT) -> cover = 2 + 1 + 1 = 4 rects
    def addcross(x, y):
        if x < 4 and y < 4:
            return DARK
        if x >= 12 and y >= 12:
            return DOT
        return CROSS
    write_ppm("addcross.ppm", 16, 16, addcross)

    print("  done (3 PPMs; the PGX decide is asserted by the forge output)")


if __name__ == "__main__":
    main()
