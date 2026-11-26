#!/usr/bin/env python3
"""gen_v53_fixture_ns.py — the v53 namespace fixture generator (the scope
layer: namespaces + visibility, proven by byte-identity).

demo/ns_libraries/ — LIBPATROL, a two-library game that exercises the whole
scope surface on a real cart:
  * host.lila        — the root-namespace game shell (entry fns live here)
  * lib_weapons.lila — namespace weapons: an entity with a PRIVATE field,
                       a global block with a PRIVATE member, a PRIVATE
                       every-timer fn (engine-invoked, nobody else), public
                       fire/damage surface
  * lib_fx.lila      — namespace fx: a pool with a PRIVATE field, a dict,
                       a queue, and a NESTED namespace (fx::ui) so the
                       context-resolved path form (`ui::count` from inside
                       fx) is exercised on the real thing
  * flat.lila        — the SAME game spelled without namespaces: every
                       declaration at the root under collision-free names,
                       in the SAME declaration order the include splice
                       produces
  * game.libyte      — compiled from host.lila (committed)

THE PROOF: host.lila and flat.lila compile to BYTE-IDENTICAL .libyte blobs
(the wire carries indices, never names — namespaces compile away exactly,
private markers included). --check re-builds both from the committed
sources and proves the committed game.libyte is byte-identical to a fresh
host build AND to a fresh flat build.
"""
import os, subprocess, sys, hashlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "demo", "ns_libraries")
LILAC = os.path.join(ROOT, "compiler", "target", "release", "lilac")


def sha(path: str) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def build(src: str, out: str) -> None:
    r = subprocess.run([LILAC, "build", src, "-o", out],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        sys.exit(1)


def main() -> int:
    host = os.path.join(FIX, "host.lila")
    flat = os.path.join(FIX, "flat.lila")
    committed = os.path.join(FIX, "game.libyte")
    for p in (host, flat, committed):
        if not os.path.exists(p):
            print("missing fixture file:", p)
            return 1

    fresh_host = "/tmp/v53_host.libyte"
    fresh_flat = "/tmp/v53_flat.libyte"
    build(host, fresh_host)
    build(flat, fresh_flat)

    if "--check" in sys.argv:
        ok = True
        # (1) the committed blob is regen-exact from the namespaced sources
        if sha(committed) != sha(fresh_host):
            print("FAIL: committed game.libyte != fresh host.lila build")
            ok = False
        # (2) THE PROOF: namespaced and flat builds are byte-identical
        if sha(fresh_host) != sha(fresh_flat):
            print("FAIL: host.lila and flat.lila builds differ — namespaces no longer compile away")
            print("  host:", sha(fresh_host))
            print("  flat:", sha(fresh_flat))
            ok = False
        if ok:
            print("v53 ns fixture: regen-exact + byte-identity PROVEN "
                  "(sha {} )".format(sha(committed)[:16]))
        return 0 if ok else 1

    # regen mode: rebuild the committed blob from the namespaced sources
    build(host, committed)
    print("v53 ns fixture: game.libyte rebuilt (sha {} )".format(sha(committed)[:16]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
