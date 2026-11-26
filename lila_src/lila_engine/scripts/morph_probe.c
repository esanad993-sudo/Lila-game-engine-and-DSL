/* morph_probe.c — the v57 runtime cell proof (the morph-door rung).
 *
 * THE CLAIM: the imported morph landing's blended cells are HAND-DERIVABLE
 * — the standing fixed-blend idiom (pos = bind + w0*m0 + w1*m1, a Q0.8
 * fixed mul per target, plain adds) reproduces the exact Q24.8 algebra:
 *
 *   the banner lands: base verts (x -1024/0/1024), deltas m0/m1 (2048
 *   cells = 8 units at scale 256.0; 2048 = 2^11 so (w*2048)>>8 = w*8 is
 *   EXACT for every integer weight cell), mw row [64, 128].
 *
 *   frame F (tick = F-1; phase p = (F-1) % 9; w0 = 64+16p, w1 = 128-16p):
 *     v0/v1.x = -1024 + 8*w0 = -512 + 128p
 *     v2/v3.x =           8*(w0+w1) = 1536   (INVARIANT — the pinned
 *                                middle rides BOTH targets at a constant
 *                                weight sum; the demo's whole point)
 *     v4/v5.x = 1024 + 8*w1 = 2048 - 128p
 *     y/z never move.
 *   Frame 10 wraps the 9-phase cycle: p = 9 % 9 = 0 — the frame-1 cells
 *   again (determinism across the modulo).
 *
 * This proves the WHOLE chain at runtime: the glTF morph decode (targets
 * + weights), the Q0.8-of-256 mw landing, the delta arrays' Q24.8 scale
 * sharing, the blend idiom's fixed mul256 renorm, and the game-owned
 * weight animation — against the COMMITTED liblila_c.so, zero engine
 * bytes, zero host bytes.
 *
 * Build+run from the repo root (the v57 negtest calls this):
 *   cc -O2 -o /tmp/morph_probe scripts/morph_probe.c -ldl \
 *     && /tmp/morph_probe . demo/forge_morph/morph_blend.libyte
 */
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

typedef int (*init_fn)(const unsigned char *, size_t);
typedef void (*frame_fn)(void);
typedef unsigned (*u32_fn)(void);
typedef int (*i32_fn_u32)(unsigned);

static int fails = 0;

static void chk(int cond, const char *what) {
    if (!cond) {
        printf("  FAIL: %s\n", what);
        fails++;
    } else {
        printf("  ok: %s\n", what);
    }
}

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *cart = argc > 2 ? argv[2]
        : "demo/forge_morph/morph_blend.libyte";
    char so[512], cart_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(cart_path, sizeof cart_path, "%s/%s", root, cart);

    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    init_fn lila_init = (init_fn)dlsym(h, "lila_init");
    frame_fn lila_frame = (frame_fn)dlsym(h, "lila_frame");
    u32_fn lila_array_count = (u32_fn)dlsym(h, "lila_array_count");
    i32_fn_u32 lila_array_cells = (i32_fn_u32)dlsym(h, "lila_array_cells");
    typedef const unsigned char *(*ptr_fn)(unsigned);
    ptr_fn lila_array_ptr = (ptr_fn)dlsym(h, "lila_array_ptr");
    if (!lila_init || !lila_frame || !lila_array_count ||
        !lila_array_cells || !lila_array_ptr) {
        printf("missing ABI symbols\n");
        return 2;
    }

    FILE *f = fopen(cart_path, "rb");
    if (!f) { printf("cannot open %s\n", cart_path); return 2; }
    static unsigned char buf[1 << 20];
    size_t n = fread(buf, 1, sizeof buf, f);
    fclose(f);
    if (lila_init(buf, n) != 0) { printf("lila_init rejected the cart\n"); return 2; }

    /* classify the arrays AFTER one frame: at init time mq is the
     * un-blended base and its content equals bind's (both start -1024),
     * so the hand-known signatures collide; after frame 1 mq is blended
     * (x0 = -512) and every 18-cell array is unique. mq_mw (2) and
     * mq_idx (12) are unique by capacity; the FOUR 18-cell arrays (mq,
     * bind, mq_m0, mq_m1) are classified by content (the v48 probe
     * class): bind starts -1024 with y=1024 at v1; m0 starts 2048 with a
     * zero tail; m1 starts 0 with a 2048 tail; mq is the remainder. */
    lila_frame();
    int done = 1;
    unsigned n_arrs = lila_array_count();
    int mw = -1, idx = -1, bind = -1, m0 = -1, m1 = -1, mq = -1;
    for (unsigned a = 0; a < n_arrs; a++) {
        int cells = lila_array_cells(a);
        if (cells == 2) mw = (int)a;
        else if (cells == 12) idx = (int)a;
        else if (cells == 18) {
            const int *c = (const int *)lila_array_ptr(a);
            if (c[0] == -1024 && c[4] == 1024 && c[6] == 0) bind = (int)a;
            else if (c[0] == 2048 && c[12] == 0) m0 = (int)a;
            else if (c[0] == 0 && c[12] == 2048 && c[6] == 2048) m1 = (int)a;
            else mq = (int)a;
        }
    }
    if (mw < 0 || idx < 0 || bind < 0 || m0 < 0 || m1 < 0 || mq < 0) {
        printf("morph arrays not found (n_arrs=%u)\n", n_arrs);
        return 2;
    }
    printf("morph: mw=%d idx=%d bind=%d m0=%d m1=%d mq=%d (n_arrs=%u)\n",
           mw, idx, bind, m0, m1, mq, n_arrs);

    /* THE BAKED ROWS (never mutate) */
    {
        const int *w = (const int *)lila_array_ptr((unsigned)mw);
        chk(w[0] == 64 && w[1] == 128,
            "the mw row lands Q0.8-of-256: [64, 128] (0.25, 0.5)");
        const int *ix = (const int *)lila_array_ptr((unsigned)idx);
        chk(ix[0] == 0 && ix[1] == 1 && ix[2] == 2 && ix[3] == 1 && ix[4] == 3
            && ix[5] == 2 && ix[6] == 2 && ix[7] == 3 && ix[8] == 4 && ix[9] == 3
            && ix[10] == 5 && ix[11] == 4,
            "the idx row rides as u32 raw int cells (the 4-tri fan)");
        const int *d0 = (const int *)lila_array_ptr((unsigned)m0);
        chk(d0[0] == 2048 && d0[3] == 2048 && d0[6] == 2048 && d0[9] == 2048
            && d0[12] == 0 && d0[15] == 0,
            "m0 lands Q24.8 deltas: +8 units = 2048 cells on v0..3");
        const int *d1 = (const int *)lila_array_ptr((unsigned)m1);
        chk(d1[0] == 0 && d1[3] == 0 && d1[6] == 2048 && d1[9] == 2048
            && d1[12] == 2048 && d1[15] == 2048,
            "m1 lands Q24.8 deltas: +8 units = 2048 cells on v2..5");
    }

    /* THE BLENDED CELLS at frames 1, 3, 5, 9 — and 10 (the cycle wrap) */
    static const int frames[5] = { 1, 3, 5, 9, 10 };
    for (int fi = 0; fi < 5; fi++) {
        int F = frames[fi];
        while (done < F) { lila_frame(); done++; }
        int p = (F - 1) % 9;
        int w0 = 64 + 16 * p, w1 = 128 - 16 * p;
        int x0 = -1024 + 8 * w0;      /* -512 + 128p */
        int x2 = 8 * (w0 + w1);       /* 1536, invariant */
        int x4 = 1024 + 8 * w1;       /* 2048 - 128p */
        const int *c = (const int *)lila_array_ptr((unsigned)mq);
        printf("frame %d (p=%d, w0=%d, w1=%d):\n", F, p, w0, w1);
        chk(c[0] == x0 && c[3] == x0, "v0/v1.x exact (target 0 only)");
        chk(c[6] == x2 && c[9] == x2, "v2/v3.x exact (BOTH targets, pinned)");
        chk(c[12] == x4 && c[15] == x4, "v4/v5.x exact (target 1 only)");
        chk(c[1] == 0 && c[4] == 1024 && c[10] == 1024 && c[16] == 1024,
            "y never moves (the deltas carry no y)");
        chk(c[2] == 0 && c[8] == 0 && c[14] == 0 && c[17] == 0,
            "z stays at bind (0)");
    }

    /* the baked arrays and the bind copy never mutate (the blend reads
     * bind, writes mq — the accumulation trap the doctrine exists for) */
    {
        const int *b = (const int *)lila_array_ptr((unsigned)bind);
        chk(b[0] == -1024 && b[6] == 0 && b[12] == 1024,
            "the bind copy is frozen (the v34/v47 doctrine)");
        const int *d0 = (const int *)lila_array_ptr((unsigned)m0);
        const int *d1 = (const int *)lila_array_ptr((unsigned)m1);
        const int *w = (const int *)lila_array_ptr((unsigned)mw);
        chk(d0[0] == 2048 && d1[12] == 2048 && w[0] == 64,
            "the baked delta/mw rows never mutate");
    }

    printf(fails ? "MORPH PROBE: %d FAILURES\n" : "MORPH PROBE: ALL GREEN\n", fails);
    return fails ? 1 : 0;
}
