#!/usr/bin/env python3
"""gen_v44_fixture_qoi.py — the v44 PALETTE-ALPHA PGX fixture (demo/forge_pgx/).

The door the v42 generator named: "the palette-alpha class (mid-alpha PGX
palette entries, alpha-0 no-quad regions) needs an alpha-carrying source
(QOI)". PPM carries no alpha channel, so every v42 PGX palette entry was
opaque (a=255) and three PGX1 classes had NEVER met a gated browser leg:

  * MID-ALPHA palette entries — the payload's alpha byte (0 < a < 255)
    modulates the quad coverage: chan_mul(pal_a, tint_a). v42 only ever
    produced coverage values from OPAQUE palette entries (the tint did
    all the modulating); the parser->JS->shader chain's fidelity to the
    PAYLOAD alpha byte was unproven.
  * [R,G,B,0] — a colored-but-fully-transparent entry: try_cover EMITS
    rects for it (only exact [0,0,0,0] is the no-quad), and putPx turns
    each into a no-op (the convex arm's a==0 hard pass-through; under
    gamma+dither the ADDITIVE arm is NOT a no-op — the engine's putPx
    dithers the DST through the LUT round-trip there: L2S[lutIdx(S2L[d]
    + dth)] — the strongest class this fixture carries).
  * [0,0,0,0] — the no-quad corner: try_cover skips it entirely, ZERO
    rects ever ship for those pixels (the decoder leaves them at the
    background; the sprite's own declared under-fill stays).

THE IMAGE (16x16, 5 exact RGBA colors — the QOI encoder below emits one
QOI_OP_RGBA per pixel; simple is auditable, the decoder covers the other
opcodes in its own round-trip tests):

  AHULL  (0x70,0xC0,0x90, 140) — the dominant mid-alpha fill
  AOPQ   (0x30,0x50,0xA0, 255) — one opaque block (the mixed palette)
  ASTRIPE(0xF0,0xE0,0x50,  96) — the second mid-alpha band
  GHOST  (0xC0,0x40,0x40,   0) — rects ship, render as no-ops
  VOID   (0,0,0,0)               — the no-quad class (zero rects)

Layout (x right, y down):
  VOID  corner x[0,4)  y[12,16)   (bottom-left)  — no rects
  GHOST corner x[12,16) y[12,16)  (bottom-right) — rects, invisible
  OPQ   block   x[2,6)  y[2,6)                    — opaque inside alpha
  STRIPE band   y[7,9)  x[2,14)                   — the 96-alpha stripe
  HULL  everywhere else

The greedy cover (row-major, grow-right-then-down, per color in
first-appearance palette order) yields 10 rects:
  HULL 7 (y0..1 full / y2..11 x0..1 / y2..6 x6..15 / y6 x2..5 /
          y7..11 x14..15 / y9..11 x2..13 / y12..15 x4..11)
  OPQ 1, STRIPE 1, GHOST 1  —  VOID 0 by the no-quad rule.
PGX bytes = 6 + 5*4 + 2 + 10*9 = 138; the strongest palette encode
(5 uniques -> 4bpp) = 2 + 5*4 + 2 + 128 = 152. PGX WINS by 14B — the
contest the gate pins (a framed layout costs more rects and LOSES; the
full-bleed-ish hull keeps the cover small, the v42 doctrine).

All three alpha classes ride BOTH blend arms: the cart (web_probe_pgx.lila)
declares #alpha (convex quads) and #addalpha (add:true — the additive
arm, where GHOST meets the gamma+dither LUT-dither class).
"""
import os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "..", "demo", "forge_pgx")

AHULL = (0x70, 0xC0, 0x90, 140)
AOPQ = (0x30, 0x50, 0xA0, 255)
ASTRIPE = (0xF0, 0xE0, 0x50, 96)
GHOST = (0xC0, 0x40, 0x40, 0)
VOID = (0, 0, 0, 0)

W = H = 16


def pixel(x, y):
    if x < 4 and y >= 12:
        return VOID
    if x >= 12 and y >= 12:
        return GHOST
    if 7 <= y < 9 and 2 <= x < 14:
        return ASTRIPE
    if 2 <= x < 6 and 2 <= y < 6:
        return AOPQ
    return AHULL


def encode_qoi_rgba(w, h, px):
    """One QOI_OP_RGBA (0xFF) per pixel — the minimal auditable encoder.

    Header: 'qofI'-style magic 'qoif', u32 BE w/h, u8 channels=4, u8
    colorspace=0 (sRGB with linear alpha — img.rs accepts either, the
    byte is informational). End marker: 7x 0x00 then 0x01.
    """
    o = bytearray(b"qoif")
    o += w.to_bytes(4, "big") + h.to_bytes(4, "big")
    o += bytes([4, 0])
    for y in range(h):
        for x in range(w):
            o += bytes([0xFF]) + bytes(px(x, y))
    o += b"\x00" * 7 + b"\x01"
    return bytes(o)


def main():
    os.makedirs(OUT, exist_ok=True)
    data = encode_qoi_rgba(W, H, pixel)
    path = os.path.join(OUT, "alpha.qoi")
    with open(path, "wb") as f:
        f.write(data)
    print(f"v44 palette-alpha fixture -> {path}: {W}x{H}, 5 RGBA colors, "
          f"{len(data)} B (per-pixel QOI_OP_RGBA)")


if __name__ == "__main__":
    main()
