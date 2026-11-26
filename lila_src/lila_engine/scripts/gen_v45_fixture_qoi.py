#!/usr/bin/env python3
"""gen_v45_fixture_qoi.py — the v45 ATLAS-TEXEL-ALPHA fixture (demo/forge_tex/).

The queue's named rung after v44: "the atlas-TEXEL mid-alpha class (a QOI
fixture through the ATLAS decide on the T cart — no texel with 0 < a < 255
has met a gated leg either)". v44 proved the PAYLOAD alpha byte through the
PGX1 quads chain; the ATLAS side of the same class was still untouched:
every atlas texture in every gated cart shipped from a PPM (P6 = RGB, the
decoder pins a=255), so the textured pass's coverage was ALWAYS
chan_mul(255, tint_a) — tint-derived. The texel's own alpha byte through
the ATL1 page -> the NEAREST sample -> chan_mul(texel_a, tint_a) had
NEVER met a gated leg, on either blend arm, under any knob state.

THE DECIDE (why this image lands in the atlas, not PGX): the forge's
ordered candidates try PGX first (after Gradient) — but ONLY when
try_cover returns a blob AND it beats the strongest palette encode in
bytes. This image has 141 unique RGBA colors (the 5 structured classes
below + 136 unique-noise pixels): pgx::try_cover bails at MAX_COLORS=16,
so PGX is not even a candidate. A8 (single color + varying alpha) is
next: its decoder emits WHITE (r=g=b=255) — with 4+ distinct rgb colors
the round-trip residual is nonzero, A8 demotes. Palette(8) verifies
exact (the palette bank is RGBA32 — the alpha byte rides the bank) and
ships: "141 unique colors -> 8bpp indices + bank". The atlas page itself
is built from decode_with(surface, Palette(8), ...) — the ORIGINAL
pixels, alpha intact — and that page is what the browser samples.

THE IMAGE (16x16 RGBA; the encoder emits one QOI_OP_RGBA per pixel —
the same minimal auditable form as v44's generator):

  AOPQ   (0x30,0x50,0xA0, 255) — the opaque control block, TOP-LEFT
         x[0,4) y[0,4). The wgpu tier-safe anchor reads the top-left 3x3
         texels of every span: opaque texels keep a_out at the proven
         chan_mul(255,255)=254 class there (the anchor's band math is
         unchanged by this rung).
  AHULL  (0x70,0xC0,0x90, 140) — the dominant mid-alpha fill x[4,12)
         y[2,10): the payload coverage class, white tint ->
         chan_mul(140,255) = 139 (the exact coverage v44's PGX hull
         produced — the same number through a different door).
  ASTRIPE(0xF0,0xE0,0x50,  96) — the second mid-alpha band x[4,12)
         y[10,11): chan_mul(96,255) = 95.
  GHOST  (0xC0,0x40,0x40,   0) — colored-but-fully-transparent TEXELS
         x[0,4) y[6,10): the atlas pixel ships [R,G,B,0], the sample's
         alpha modulates to 0 — putPx's a==0 hard no-op on the convex
         arm; under gamma+dither the ADDITIVE arm is NOT a no-op
         (L2S[lutIdx(S2L[d] + dth)] — the DST dithers through the LUT
         round-trip; v44 proved this class through the PGX palette, this
         rung proves it through the atlas page).
  VOID   (0,0,0,0)             — x[12,16) y[12,16): black-transparent
         texels — same no-op algebra, sc=0 as well.
  NOISE  136 unique (r,g,b,255) pixels — everywhere else. The atlas
         FORCING field: >16 uniques kills try_cover (MAX_COLORS), the
         byte contest never even runs. Every noise pixel is asserted
         unique and disjoint from the five structured colors (the
         generator mutates b deterministically on collision).

All five classes ride BOTH blend arms: the T cart (web_probe_tex.lila)
draws #alphatex THREE times, append-only (the standalone @ (400,96) white
tint + the mid-over-mid STACK @ (404,100) tint 0x80808080 + the PURE
instance @ (204,64) white tint), the Add cart (web_probe_add.lila) draws
#addalpha add:true the same three ways (the additive STACK rides tint
0x80C0FF80). The 15/16 uv stretch (16 texels over the 15px oracle span)
parks the standalone's stripe/void rows INSIDE the stack span, so the
PURE instance carries every class's single-blend leg; the stack's own
VOID/NOISE corner lands OUTSIDE instance 1 (x > 407) — the stack's
GHOST rides instance-1's live content (the no-op-over-live-dst class)
and its VOID carries the fill2-only under-fill chain. [The dead session
that generated this fixture planned two draws per cart and claimed the
"VOID corner inside the stack" — the 15/16 stretch makes that
geometrically impossible; the shipped three-draw plan supersedes it,
proven by the named ada_void2/ada_stack_ghost probes.]
"""
import os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "..", "demo", "forge_tex")

AOPQ = (0x30, 0x50, 0xA0, 255)
AHULL = (0x70, 0xC0, 0x90, 140)
ASTRIPE = (0xF0, 0xE0, 0x50, 96)
GHOST = (0xC0, 0x40, 0x40, 0)
VOID = (0, 0, 0, 0)

W = H = 16


_NOISE_MEMO = {}


def noise_color(x, y):
    """Deterministic per-pixel noise; b mutates until the color is free
    (disjoint from the structured classes and every earlier noise px)."""
    if (x, y) in _NOISE_MEMO:
        return _NOISE_MEMO[(x, y)]
    taken = {AOPQ, AHULL, ASTRIPE, GHOST, VOID} | set(_NOISE_MEMO.values())
    r = (x * 37 + y * 17 + 11) & 0xFF
    g = (x * 23 + y * 29 + 5) & 0xFF
    b = (x * 11 + y * 41 + 200) & 0xFF
    while (r, g, b, 255) in taken:
        b = (b + 1) & 0xFF
    out = (r, g, b, 255)
    _NOISE_MEMO[(x, y)] = out
    return out


def pixel(x, y):
    if x < 4 and y < 4:
        return AOPQ
    if 4 <= x < 12 and 2 <= y < 10:
        return AHULL
    if 4 <= x < 12 and y == 10:
        return ASTRIPE
    if x < 4 and 6 <= y < 10:
        return GHOST
    if x >= 12 and y >= 12:
        return VOID
    return noise_color(x, y)


def encode_qoi_rgba(w, h, px):
    """One QOI_OP_RGBA (0xFF) per pixel — the minimal auditable encoder."""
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
    # the atlas-forcing invariant: unique colors > pgx::MAX_COLORS (16)
    all_px = [pixel(x, y) for y in range(H) for x in range(W)]
    uniq = set(all_px)
    assert len(uniq) == 5 + 136 == 141, f"unique colors {len(uniq)} != 141"
    data = encode_qoi_rgba(W, H, pixel)
    path = os.path.join(OUT, "alphatex.qoi")
    with open(path, "wb") as f:
        f.write(data)
    print(f"v45 atlas-texel-alpha fixture -> {path}: {W}x{H}, 141 RGBA colors "
          f"(5 structured + 136 noise), {len(data)} B (per-pixel QOI_OP_RGBA)")


if __name__ == "__main__":
    main()
