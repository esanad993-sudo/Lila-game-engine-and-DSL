#!/usr/bin/env python3
"""gen_asset_blob.py — deterministic pseudorandom asset blob for the v24
plane-split showcase (demo/asset_showcase.lila).

Deterministic on purpose: the sealed .libyte embeds these bytes, so a
regeneration must reproduce them bit-for-bit (seeded MT19937, little-endian
u32 words with the layout the showcase's draw() expects: bits 0..11 x,
12..23 y, 24..31 twinkle).
"""
import random
import struct
import sys

def main() -> None:
    if len(sys.argv) != 3:
        print("usage: gen_asset_blob.py OUT SIZE_BYTES")
        sys.exit(2)
    out, size = sys.argv[1], int(sys.argv[2])
    if size % 4 != 0:
        print("size must be word-aligned (multiple of 4)")
        sys.exit(2)
    rng = random.Random(1337)  # seeded: reproducible seal
    with open(out, "wb") as f:
        for _ in range(size // 4):
            x = rng.randrange(4096)
            y = rng.randrange(4096)
            tw = rng.randrange(256)
            f.write(struct.pack("<I", x | (y << 12) | (tw << 24)))

if __name__ == "__main__":
    main()
