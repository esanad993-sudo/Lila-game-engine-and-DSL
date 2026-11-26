/* morphclip_probe.c — the v60 runtime cell proof (the weights-channel rung).
 *
 * THE CLAIM: the clip-driven morph blend is HAND-DERIVABLE — the clips
 * recipe's TRANSLATION law (a pure fixed lerp) applied to the weight
 * track's Q0.8-of-256 cells, then the v57 blend idiom, reproduces the
 * exact Q24.8 algebra:
 *
 *   the wobble lands: base verts (x -1024/0/1024), deltas m0/m1 (2048
 *   cells = 8 units at scale 256.0; 2048 = 2^11 so (w*2048)>>8 = w*8 is
 *   EXACT for every integer weight cell), mw row [64, 128] (the INITIAL
 *   state, the v57 law), the clip "bloom" 3 keys with the weight track
 *   [64,128 | 128,64 | 192,0] (keyframe-major).
 *
 *   the clock t = tick * 0.25 s: 4 frames per key, every span alpha an
 *   exact dyadic — the fixed lerp on the weight cells is EXACT:
 *     frame F (tick = F-1):
 *       F 1..4: k=0, al=(F-1)/4 -> w0 = 64+16(F-1), w1 = 128-16(F-1)
 *       F 5..8: k=1, al=(F-5)/4 -> w0 = 128+16(F-5), w1 = 64-16(F-5)
 *       F >= 9: t >= 2 s -> HOLD at k2 (al = 1): w = [192, 0]
 *     v0/v1.x = -1024 + 8*w0     v4/v5.x = 1024 + 8*w1
 *     v2/v3.x = 8*(w0+w1) = 1536 (INVARIANT — every key's weight sum is
 *                192, so the pinned middle never moves through ANY
 *                linear interp of the pair — the v57 invariant class,
 *                proven here through the clip's own track)
 *
 * This proves the WHOLE chain at runtime: the glTF weights-channel
 * decode (the mesh-node routing, the SCALAR count law), the Q0.8-of-256
 * track landing (keyframe-major), the static mw row's initial-state law,
 * the authored span search + fixed lerp + hold-past-last-key, and the
 * blend idiom's fixed mul256 renorm — against the COMMITTED
 * liblila_c.so, zero engine bytes, zero host bytes.
 *
 * Build+run from the repo root (the v60 negtest calls this):
 *   cc -O2 -o /tmp/morphclip_probe scripts/morphclip_probe.c -ldl \
 *     && /tmp/morphclip_probe . demo/forge_morphclip/morphclip.libyte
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
        : "demo/forge_morphclip/morphclip.libyte";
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

    /* classify the arrays AFTER one frame (the v48/v57 probe class): at
     * init time mq is the un-blended base (x0 = -1024, colliding with
     * bind); after frame 1 mq is blended (x0 = -512). Capacities are
     * unique: 18 (mq/bind/m0/m1 — split by content), 12 (idx), 2 (mw),
     * 3 (c0_t), 6 (c0_mw). */
    lila_frame();
    int done = 1;
    unsigned n_arrs = lila_array_count();
    int mw = -1, idx = -1, bind = -1, m0 = -1, m1 = -1, mq = -1, ct = -1, cmw = -1;
    for (unsigned a = 0; a < n_arrs; a++) {
        int cells = lila_array_cells(a);
        if (cells == 2) mw = (int)a;
        else if (cells == 3) ct = (int)a;
        else if (cells == 6) cmw = (int)a;
        else if (cells == 12) idx = (int)a;
        else if (cells == 18) {
            const int *c = (const int *)lila_array_ptr(a);
            if (c[0] == -1024 && c[4] == 1024 && c[6] == 0) bind = (int)a;
            else if (c[0] == 2048 && c[12] == 0) m0 = (int)a;
            else if (c[0] == 0 && c[12] == 2048 && c[6] == 2048) m1 = (int)a;
            else mq = (int)a;
        }
    }
    if (mw < 0 || idx < 0 || bind < 0 || m0 < 0 || m1 < 0 || mq < 0
        || ct < 0 || cmw < 0) {
        printf("morphclip arrays not found (n_arrs=%u: mw=%d idx=%d bind=%d "
               "m0=%d m1=%d mq=%d ct=%d cmw=%d)\n",
               n_arrs, mw, idx, bind, m0, m1, mq, ct, cmw);
        return 2;
    }
    printf("morphclip: mw=%d idx=%d bind=%d m0=%d m1=%d mq=%d ct=%d cmw=%d "
           "(n_arrs=%u)\n", mw, idx, bind, m0, m1, mq, ct, cmw, n_arrs);

    /* THE BAKED ROWS (never mutate) — the v60 landing's own contract */
    {
        const int *w = (const int *)lila_array_ptr((unsigned)mw);
        chk(w[0] == 64 && w[1] == 128,
            "the mw row lands Q0.8-of-256: [64, 128] (0.25, 0.5) — the INITIAL state");
        const int *t = (const int *)lila_array_ptr((unsigned)ct);
        chk(t[0] == 0 && t[1] == 256 && t[2] == 512,
            "the clip grid lands Q24.8 seconds: [0, 256, 512]");
        const int *wt = (const int *)lila_array_ptr((unsigned)cmw);
        chk(wt[0] == 64 && wt[1] == 128 && wt[2] == 128 && wt[3] == 64
            && wt[4] == 192 && wt[5] == 0,
            "the weight track lands Q0.8-of-256 keyframe-major: "
            "[64,128 | 128,64 | 192,0]");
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

    /* THE BLENDED CELLS at every frame class: k=0's span, the k=0->k=1
     * key switch, k=1's span, and the HOLD past the last key (frames
     * 9..12 — the hold-past-last-key law, checked three frames deep) */
    static const int wt[12][2] = {
        {64, 128}, {80, 112}, {96, 96}, {112, 80},   /* F 1..4: k=0 */
        {128, 64}, {144, 48}, {160, 32}, {176, 16},  /* F 5..8: k=1 */
        {192, 0}, {192, 0}, {192, 0}, {192, 0},      /* F 9..12: HOLD */
    };
    for (int F = 1; F <= 12; F++) {
        while (done < F) { lila_frame(); done++; }
        int w0 = wt[F - 1][0], w1 = wt[F - 1][1];
        int x0 = -1024 + 8 * w0;
        int x2 = 8 * (w0 + w1);   /* 1536 — the invariant middle */
        int x4 = 1024 + 8 * w1;
        const int *c = (const int *)lila_array_ptr((unsigned)mq);
        printf("frame %d (w0=%d, w1=%d):\n", F, w0, w1);
        chk(c[0] == x0 && c[3] == x0, "v0/v1.x exact (target 0 only)");
        chk(c[6] == x2 && c[9] == x2, "v2/v3.x exact (BOTH targets, pinned at 1536)");
        chk(c[12] == x4 && c[15] == x4, "v4/v5.x exact (target 1 only)");
        chk(c[1] == 0 && c[4] == 1024 && c[10] == 1024 && c[16] == 1024,
            "y never moves (the deltas carry no y)");
        chk(c[2] == 0 && c[8] == 0 && c[14] == 0 && c[17] == 0,
            "z stays at bind (0)");
    }

    /* frame 1 == the landed mw row (the initial-state law): the clip's
     * first key IS the rest weights — the disciplined export — so the
     * mw-driven blend and the clip-driven blend agree exactly at F=1 */
    {
        const int *w = (const int *)lila_array_ptr((unsigned)mw);
        const int *wt_row = (const int *)lila_array_ptr((unsigned)cmw);
        chk(w[0] == wt_row[0] && w[1] == wt_row[1],
            "the clip's first key == the landed mw row (k0 = the rest weights)");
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
        const int *t = (const int *)lila_array_ptr((unsigned)ct);
        const int *wt = (const int *)lila_array_ptr((unsigned)cmw);
        chk(d0[0] == 2048 && d1[12] == 2048 && w[0] == 64,
            "the baked delta/mw rows never mutate");
        chk(t[2] == 512 && wt[4] == 192,
            "the baked clip rows (grid + weight track) never mutate");
    }

    printf(fails ? "MORPHCLIP PROBE: %d FAILURES\n" : "MORPHCLIP PROBE: ALL GREEN\n", fails);
    return fails ? 1 : 0;
}
