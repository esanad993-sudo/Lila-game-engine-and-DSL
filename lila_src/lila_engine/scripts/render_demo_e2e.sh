#!/usr/bin/env bash
# render_demo_e2e.sh — v78 OPT_RENDER STAGED-B: the END-TO-END demo gate.
#
# THE SUBJECT: demo/render_demo.lila — a real game driving the analytic
# draw plane from its own draw fns (docs/OPT_RENDER.md section 8). One
# drawq(#arch, ...) per archetype streams 24 B rows into per-archetype
# rings; the engine's analytic leg stages them into the game's OWN
# synthesized renderer (buildFromDrawq + frameFromDrawq — zero host code).
#
# THE LEGS:
#   1/4 RINGS         the flood twin MUST latch (exit 4 — the manifest's
#                    capacities are HARD ring limits; dropped rows are
#                    corruption, not degradation)
#   2/4 PLANE         --dump-drawq: the last frame's rows in ring order
#                    (the DQPL format; the plane lives OUTSIDE c.mem)
#   3/4 BRIDGE        zig test test_render_demo.zig — 45 tests: the
#                    row->spec law BIT-EXACT against buildTable's own
#                    expressions (capsule z0/z1 = -/+2.5, rb = 3.25; box
#                    k012 = 1/r, rb = 0.8660254), the wire laws, the
#                    engine integration, the PPM determinism
#   4/4 DETERMINISM   the cart recompiles byte-identical; the dump reruns
#                    byte-identical (rows append in draw order; the
#                    counting sort is integer-keyed — the v27 drawlist law)
#   5/4 TIER          build_game.sh --render: the game on its OWN
#                    synthesized renderer, interp-vs-AOT movies AND plane
#                    dumps byte-identical (both tiers append through the
#                    one lila_drawq leaf — tier-identical by construction)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="$ROOT/runtime"
LILAC=$ROOT/compiler/target/release/lilac
if [ -n "${LILAC_BIN:-}" ]; then LILAC="$LILAC_BIN"; fi
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)";
elif [ -x /home/z/my-project/.toolchains/zig-x86_64-linux-0.16.0/zig ]; then ZIG=/home/z/my-project/.toolchains/zig-x86_64-linux-0.16.0/zig;
else ZIG="$HOME/.local/zig/zig"; fi
if [ ! -x "$LILAC" ]; then echo "lilac not built: (cd compiler && cargo build --release)" >&2; exit 2; fi

OUT="$ROOT/build/render_demo_e2e"
rm -rf "$OUT"; mkdir -p "$OUT"

echo "== 1/4 RINGS: the flood twin MUST latch (the negative law) =="
"$LILAC" build "$ROOT/demo/render_demo.lila" -o "$OUT/demo.libyte" >/dev/null
"$LILAC" build "$ROOT/demo/render_demo_flood.lila" -o "$OUT/flood.libyte" >/dev/null
( cd "$RUNTIME" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$OUT/runner" ) >/dev/null
set +e
"$OUT/runner" "$OUT/flood.libyte" --frames 30 --noauto > "$OUT/flood.log" 2>&1
FLOOD_RC=$?
set -e
[ "$FLOOD_RC" -eq 4 ] \
  || { echo "RINGS FAILED: the flood cart exited $FLOOD_RC (expected 4 — the overflow latch)"; exit 1; }
grep -q "OVERFLOW latched (slot 0" "$OUT/flood.log" \
  || { echo "RINGS FAILED: the latch message is missing"; exit 1; }
echo "  100 orbs against the 64-row ring: latched, run failed loudly (exit 4)"

echo "== 2/4 PLANE: the dump (the last frame's rows, DQPL) =="
"$OUT/runner" "$OUT/demo.libyte" --frames 90 --noauto --dump-drawq "$OUT/plane.dq" > "$OUT/demo.log" 2>&1
[ -f "$OUT/plane.dq" ] || { echo "PLANE FAILED: no dump"; exit 1; }
python3 - "$OUT/plane.dq" <<'EOF'
import sys
d = open(sys.argv[1], 'rb').read()
assert d[:4] == b'DQPL', 'bad magic'
ver, slots, rows, ovf = (int.from_bytes(d[i:i+4], 'little', signed=(i==16)) for i in (4, 8, 12, 16))
assert ver == 1 and slots == 4 and rows == 9 and ovf == -1, (ver, slots, rows, ovf)
print(f"  DQPL v{ver}: {slots} slots, {rows} rows (4 capsule + 4 box + 1 glow), overflow -1, {len(d)}B")
EOF

echo "== 3/4 BRIDGE: the row->spec law, BIT-EXACT (45 tests) =="
cp "$OUT/demo.libyte" "$RUNTIME/src/render_demo_fixture.libyte"
cp "$OUT/flood.libyte" "$RUNTIME/src/render_demo_flood_fixture.libyte"
( cd "$RUNTIME" && "$ZIG" test src/test_render_demo.zig -lc ) 2>&1 | grep -E "bridge truth|All .* tests passed" | sed 's/^/  /'

echo "== 4/4 DETERMINISM: the cart and the plane rerun byte-identical =="
"$LILAC" build "$ROOT/demo/render_demo.lila" -o "$OUT/demo_b.libyte" >/dev/null
cmp -s "$OUT/demo.libyte" "$OUT/demo_b.libyte" \
  || { echo "DETERMINISM FAILED: the cart recompile differs"; exit 1; }
"$OUT/runner" "$OUT/demo.libyte" --frames 90 --noauto --dump-drawq "$OUT/plane_b.dq" >/dev/null 2>&1
cmp -s "$OUT/plane.dq" "$OUT/plane_b.dq" \
  || { echo "DETERMINISM FAILED: the plane dump differs"; exit 1; }
echo "  .libyte recompile + DQPL rerun: byte-identical"

echo "== 5/4 TIER: the game on its OWN renderer, interp == AOT =="
if [ "${1:-}" = "--skip-tier" ]; then
  echo "  (skipped: --skip-tier)"
else
  bash "$ROOT/scripts/build_game.sh" "$ROOT/demo/render_demo.lila" -o "$OUT/game" --render --frames 60 2>&1 \
    | grep -E "movies byte-identical|drawq plane byte-identical|replays bit-identically|foreign cart refused" | sed 's/^/  /'
fi

echo ""
echo "RENDER DEMO E2E: ALL GREEN"
