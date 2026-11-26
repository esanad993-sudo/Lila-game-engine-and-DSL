/* clipwalk_probe.c — the v48 runtime cell proof (the clips-door rung).
 *
 * THE CLAIM: the imported rig's clip-driven posed cells are HAND-DERIVABLE
 * — the documented authoring laws, run against the COMMITTED liblila_c.so
 * with zero engine bytes and zero host bytes:
 *
 *   frame F (t = (F-1) * 64 cells; the span search + HOLD past the last
 *   key; alpha = the fixed div of the grid cells):
 *     translations lerp in pure Q24.8 algebra (mulF + add)
 *     rotations nlerp through the f32 software ops (the engine's softfloat
 *       is correctly-rounded IEEE — C floats on x86-64 SSE are bit-identical
 *       for + - * / sqrt) with the MANDATORY normalize before m4qt
 *     L_j = m4qt (T*R in one op); M_j = M_par[j] * L_j (the chain — the
 *       fixture's j1 is j0's CHILD, so the rigid child rides the parent's
 *       arc); S_j = M_j * IBM_j; skinv from the bind copy; the Q0.8 blend
 *
 * The probe verifies TWO layers:
 *   1. THE BAKED TABLE — every landed array's cells equal the hand-written
 *      constants (the decode + the parents-first remap + the constant
 *      tracks + the Q24.8 grids), read through the lila_array_* ABI
 *   2. THE POSED CELLS at frames 1, 3, 5, 7, 9, 11 — k=0..2 spans, the
 *      exact-keyframe hits, the mid-span nlerps, and the HOLD past the
 *      end — against the same laws computed in C from those cells
 *
 * Build+run from the repo root (the v48 negtest calls this):
 *   cc -O2 -o /tmp/clipwalk_probe scripts/clipwalk_probe.c -lm -ldl \
 *     && /tmp/clipwalk_probe . demo/forge_clips/clip_walk.libyte
 */
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

typedef int (*init_fn)(const unsigned char *, size_t);
typedef void (*frame_fn)(void);
typedef unsigned (*u32_fn)(void);
typedef int (*i32_fn_u32)(unsigned);
typedef const unsigned char *(*ptr_fn)(unsigned);

static int fails = 0;

static void chk(int cond, const char *what) {
    if (!cond) {
        printf("  FAIL: %s\n", what);
        fails++;
    } else {
        printf("  ok: %s\n", what);
    }
}

/* ---- the engine's exact Q24.8 rules (replicated in C) ---- */
static int mulF(int a, int b) { return (int)(((int64_t)a * b) >> 8); }
static int divF(int a, int b) { return (int)(((int64_t)a << 8) / b); }
static int32_t f322fix(float v) {           /* round(x*256) ties-to-even */
    return (int32_t)nearbyintf(v * 256.0f); /* x*256 is exact in f32 */
}

/* D = A * B, column-major, i64 accumulate >> 8 once (the m4mul law) */
static void m4mul_(int32_t *d, const int32_t *a, const int32_t *b) {
    for (int col = 0; col < 4; col++)
        for (int row = 0; row < 4; row++) {
            int64_t acc = 0;
            for (int k = 0; k < 4; k++)
                acc += (int64_t)a[k * 4 + row] * b[col * 4 + k];
            d[col * 4 + row] = (int32_t)(acc >> 8);
        }
}

/* verts = M * (x,y,z,1), translation added raw (the skinv law) */
static void skinv_(int32_t *out, const int32_t *m, int32_t x, int32_t y, int32_t z) {
    out[0] = (int32_t)(((int64_t)m[0] * x + (int64_t)m[4] * y + (int64_t)m[8] * z) >> 8) + m[12];
    out[1] = (int32_t)(((int64_t)m[1] * x + (int64_t)m[5] * y + (int64_t)m[9] * z) >> 8) + m[13];
    out[2] = (int32_t)(((int64_t)m[2] * x + (int64_t)m[6] * y + (int64_t)m[10] * z) >> 8) + m[14];
}

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *cart = argc > 2 ? argv[2] : "demo/forge_clips/clip_walk.libyte";
    char so[512], cart_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(cart_path, sizeof cart_path, "%s/%s", root, cart);

    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    init_fn lila_init = (init_fn)dlsym(h, "lila_init");
    frame_fn lila_frame = (frame_fn)dlsym(h, "lila_frame");
    u32_fn lila_array_count = (u32_fn)dlsym(h, "lila_array_count");
    i32_fn_u32 lila_array_cells = (i32_fn_u32)dlsym(h, "lila_array_cells");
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

    /* ---- identify the arrays: capacity + hand-known content (BEFORE any
     * frame: `rig` still holds its baked bind cells) ---- */
    unsigned n_arrs = lila_array_count();
    int rig = -1, idx = -1, jw = -1, ibm = -1, par = -1, rtr = -1, rqt = -1;
    int c0_t = -1, c0_tr = -1, c0_rq = -1, c1_t = -1, c1_tr = -1, c1_rq = -1;
    int binda = -1;
    for (unsigned a = 0; a < n_arrs; a++) {
        int cells = lila_array_cells(a);
        const int *p = (const int *)lila_array_ptr(a);
        if (cells == 18) { if (p[0] == -1024) rig = (int)a; else c0_tr = (int)a; }
        if (cells == 12) { if (p[0] == 0) idx = (int)a; else c1_tr = (int)a; }
        if (cells == 2)  { if (p[0] == -256) par = (int)a; else c1_t = (int)a; }
        if (cells == 48) jw = (int)a;
        if (cells == 32) ibm = (int)a;
        if (cells == 6)  rtr = (int)a;
        if (cells == 8)  rqt = (int)a;
        if (cells == 3)  c0_t = (int)a;
        if (cells == 24) c0_rq = (int)a;
        if (cells == 16) { if (p[3] == 256) c1_rq = (int)a; }  /* lm is scratch */
        if (cells == 30) binda = (int)a;   /* the cart's frozen bind COPY */
    }
    if (rig < 0 || idx < 0 || jw < 0 || ibm < 0 || par < 0 || rtr < 0 ||
        rqt < 0 || c0_t < 0 || c0_tr < 0 || c0_rq < 0 || c1_t < 0 ||
        c1_tr < 0 || c1_rq < 0 || binda < 0) {
        printf("arrays not found (n_arrs=%u: rig=%d idx=%d jw=%d ibm=%d par=%d "
               "rtr=%d rqt=%d c0_t=%d c0_tr=%d c0_rq=%d c1_t=%d c1_tr=%d c1_rq=%d bind=%d)\n",
               n_arrs, rig, idx, jw, ibm, par, rtr, rqt, c0_t, c0_tr, c0_rq,
               c1_t, c1_tr, c1_rq, binda);
        return 2;
    }
    printf("rig arrays found (n_arrs=%u)\n", n_arrs);
    #define CELLS(x) ((const int *)lila_array_ptr((unsigned)x))
    const int *jwc = CELLS(jw), *ibmc = CELLS(ibm), *parc = CELLS(par);
    const int *rtrc = CELLS(rtr), *rqtc = CELLS(rqt);
    const int *c0_tc = CELLS(c0_t), *c0_trc = CELLS(c0_tr), *c0_rqc = CELLS(c0_rq);
    const int *c1_tc = CELLS(c1_t), *c1_trc = CELLS(c1_tr), *c1_rqc = CELLS(c1_rq);
    const int *bindc = CELLS(rig), *idxc = CELLS(idx);

    /* ---- 1. THE BAKED TABLE — the landing proof, cell by cell ---- */
    {
        int ok = 1;
        /* the bind verts: the v47 strip, x in {-4,0,4} -> {-1024,0,1024} */
        const int want_bind[18] = {
            -1024, 0, 0,  -1024, 1024, 0,  0, 0, 0,
            0, 1024, 0,   1024, 0, 0,     1024, 1024, 0,
        };
        for (int i = 0; i < 18; i++) if (bindc[i] != want_bind[i]) ok = 0;
        chk(ok, "the bind verts land at Q24.8 (the v47 strip, unchanged)");
        const int want_idx[12] = { 0, 1, 2, 1, 3, 2, 2, 3, 4, 3, 5, 4 };
        ok = 1;
        for (int i = 0; i < 12; i++) if (idxc[i] != want_idx[i]) ok = 0;
        chk(ok, "the index buffer lands (u32 raw)");
        /* jw: fixed-integer joint cells + Q0.8 weights, sum == 256 */
        ok = 1;
        for (int v = 0; v < 6; v++) {
            int s = jwc[v * 8 + 4] + jwc[v * 8 + 5] + jwc[v * 8 + 6] + jwc[v * 8 + 7];
            if (s != 256) ok = 0;
        }
        if (jwc[0 * 8] != 0 || jwc[0 * 8 + 4] != 256) ok = 0;
        if (jwc[2 * 8 + 1] != 256 || jwc[2 * 8 + 4] != 128 || jwc[2 * 8 + 5] != 128) ok = 0;
        if (jwc[4 * 8] != 256 || jwc[4 * 8 + 4] != 256) ok = 0;
        chk(ok, "jw: joint ids x256, the 128/128 blend pair, sum == 256");
        /* IBM: T(2,0,0) and T(-2,-4,0) — inv(G0), inv(G1) from the rest chain */
        const int want_ibm[32] = {
            256, 0, 0, 0,  0, 256, 0, 0,  0, 0, 256, 0,   512, 0, 0, 256,
            256, 0, 0, 0,  0, 256, 0, 0,  0, 0, 256, 0,  -512, -1024, 0, 256,
        };
        ok = 1;
        for (int i = 0; i < 32; i++) if (ibmc[i] != want_ibm[i]) ok = 0;
        chk(ok, "the IBMs land (inv of the composed rest chain, column-major)");
        /* THE CHASSIS: par [-256 (root), 0 (slot 0)], rest TRS */
        chk(parc[0] == -256 && parc[1] == 0,
            "par: j0 is the root (-256), j1's parent is slot 0 (cell 0)");
        const int want_rtr[6] = { -512, 0, 0, 1024, 1024, 0 };
        ok = 1;
        for (int i = 0; i < 6; i++) if (rtrc[i] != want_rtr[i]) ok = 0;
        chk(ok, "rtr: the node rest translations (-2,0,0) and (4,4,0) x256");
        const int want_rqt[8] = { 0, 0, 0, 256, 0, 0, 0, 256 };
        ok = 1;
        for (int i = 0; i < 8; i++) if (rqtc[i] != want_rqt[i]) ok = 0;
        chk(ok, "rqt: the identity rest rotations (xyzw, glTF order)");
        /* c0: the 3-key grid + the tracks (j0 animated, j1 CONSTANT) */
        const int want_c0_t[3] = { 0, 256, 512 };
        ok = 1;
        for (int i = 0; i < 3; i++) if (c0_tc[i] != want_c0_t[i]) ok = 0;
        chk(ok, "c0_t: the shared grid [0, 1, 2] s at Q24.8 (t x 256)");
        const int want_c0_tr[18] = {
            -512, 0, 0,  1024, 1024, 0,    /* k0: j0 rest | j1 constant */
            -512, 0, 0,  1024, 1024, 0,    /* k1: j0 unchanged */
            -1536, 0, 0, 1024, 1024, 0,    /* k2: j0 walks to (-6,0,0) */
        };
        ok = 1;
        for (int i = 0; i < 18; i++) if (c0_trc[i] != want_c0_tr[i]) ok = 0;
        chk(ok, "c0_tr: keyframe-major, j1 the constant rest row every key");
        const int want_c0_rq[24] = {
            0, 0, 0, 256,   0, 0, 0, 256,   /* k0: identity | identity */
            0, 181, 0, 181, 0, 0, 0, 256,   /* k1: 90deg (s45 -> 181) */
            0, 256, 0, 0,   0, 0, 0, 256,   /* k2: 180deg exact | identity */
        };
        ok = 1;
        for (int i = 0; i < 24; i++) if (c0_rqc[i] != want_c0_rq[i]) ok = 0;
        chk(ok, "c0_rq: the 0/90/180-degree keys (Q24.8 xyzw), j1 constant");
        /* c1: its OWN grid, j1 animated */
        chk(c1_tc[0] == 0 && c1_tc[1] == 512, "c1_t: the independent 2-key grid [0, 2] s");
        const int want_c1_tr[12] = {
            -512, 0, 0,  1024, 1024, 0,   /* k0: j0 rest | j1 rest */
            -512, 0, 0,  3072, 1024, 0,   /* k1: j1 shifts to (12,4,0) */
        };
        ok = 1;
        for (int i = 0; i < 12; i++) if (c1_trc[i] != want_c1_tr[i]) ok = 0;
        chk(ok, "c1_tr: j1's shift on its own grid, j0 the constant row");
        ok = 1;
        for (int k = 0; k < 4; k++) {
            for (int i = 0; i < 4; i++)
                if (c1_rqc[k * 4 + i] != (i == 3 ? 256 : 0)) ok = 0;
        }
        chk(ok, "c1_rq: all-identity rotation rows (the unanimated path)");
    }

    /* ---- 2. THE POSED CELLS — the laws run in C, compared to the engine ---- */
    static const int frames[6] = { 1, 3, 5, 7, 9, 11 };
    int done = 0;
    for (int fi = 0; fi < 6; fi++) {
        int F = frames[fi];
        while (done < F) { lila_frame(); done++; }
        int t = (F - 1) * 64;
        /* the span search + alpha (the cart's own law) */
        int k = 0;
        while (k < 1 && t >= c0_tc[k + 1]) k++;
        int al = 256;
        if (t < c0_tc[2])
            al = divF(t - c0_tc[k], c0_tc[k + 1] - c0_tc[k]);
        /* the per-joint pose from the (verified) baked cells */
        int32_t M[2][16], S[2][16];
        for (int j = 0; j < 2; j++) {
            int tb = (k * 2 + j) * 3;
            int32_t tx = c0_trc[tb] + mulF(c0_trc[tb + 6] - c0_trc[tb], al);
            int32_t ty = c0_trc[tb + 1] + mulF(c0_trc[tb + 7] - c0_trc[tb + 1], al);
            int32_t tz = c0_trc[tb + 2] + mulF(c0_trc[tb + 8] - c0_trc[tb + 2], al);
            /* the quat NLERP through f32 (C SSE floats == the softfloat) */
            int qb = (k * 2 + j) * 4, qb2 = qb + 8;
            float a = (float)al / 256.0f;
            float x0 = (float)c0_rqc[qb] / 256.0f,     x1 = (float)c0_rqc[qb2] / 256.0f;
            float y0 = (float)c0_rqc[qb + 1] / 256.0f, y1 = (float)c0_rqc[qb2 + 1] / 256.0f;
            float z0 = (float)c0_rqc[qb + 2] / 256.0f, z1 = (float)c0_rqc[qb2 + 2] / 256.0f;
            float w0 = (float)c0_rqc[qb + 3] / 256.0f, w1 = (float)c0_rqc[qb2 + 3] / 256.0f;
            float nx = x0 * (1.0f - a) + x1 * a;
            float ny = y0 * (1.0f - a) + y1 * a;
            float nz = z0 * (1.0f - a) + z1 * a;
            float nw = w0 * (1.0f - a) + w1 * a;
            float d = nx * nx + ny * ny + nz * nz + nw * nw;
            float inv = 1.0f / sqrtf(d);
            int32_t qx = f322fix(nx * inv), qy = f322fix(ny * inv);
            int32_t qz = f322fix(nz * inv), qw = f322fix(nw * inv);
            /* m4qt: L_j = T(lerped) * R(nlerped) */
            int32_t lm[16];
            int xx = mulF(qx, qx), yy = mulF(qy, qy), zz = mulF(qz, qz);
            int xy = mulF(qx, qy), xz = mulF(qx, qz), yz = mulF(qy, qz);
            int wx = mulF(qw, qx), wy = mulF(qw, qy), wz = mulF(qw, qz);
            lm[0] = 256 - ((yy + zz) << 1); lm[1] = (xy + wz) << 1; lm[2] = (xz - wy) << 1; lm[3] = 0;
            lm[4] = (xy - wz) << 1; lm[5] = 256 - ((xx + zz) << 1); lm[6] = (yz + wx) << 1; lm[7] = 0;
            lm[8] = (xz + wy) << 1; lm[9] = (yz - wx) << 1; lm[10] = 256 - ((xx + yy) << 1); lm[11] = 0;
            lm[12] = tx; lm[13] = ty; lm[14] = tz; lm[15] = 256;
            /* the chain: M_j = M_par[j] * L_j (parents-first slots) */
            int p = parc[j] / 256;
            if (p >= 0) m4mul_(M[j], M[p], lm);
            else memcpy(M[j], lm, sizeof lm);
            /* S_j = M_j * IBM_j */
            m4mul_(S[j], M[j], ibmc + j * 16);
        }
        /* the blend: every vertex's active influences, Q0.8 exact — the
         * skinv inputs come from the cart's FROZEN BIND COPY (the v47
         * doctrine), never the live array */
        const int *bindcopy = (const int *)lila_array_ptr((unsigned)binda);
        int32_t want[18];
        for (int v = 0; v < 6; v++) {
            int32_t ax = 0, ay = 0, az = 0;
            for (int i = 0; i < 4; i++) {
                int wt = jwc[v * 8 + 4 + i];
                if (wt > 0) {
                    int jj = jwc[v * 8 + i] / 256;
                    int32_t s0[3];
                    skinv_(s0, S[jj], bindcopy[v * 3], bindcopy[v * 3 + 1], bindcopy[v * 3 + 2]);
                    ax += mulF(wt, s0[0]);
                    ay += mulF(wt, s0[1]);
                    az += mulF(wt, s0[2]);
                }
            }
            want[v * 3] = ax; want[v * 3 + 1] = ay; want[v * 3 + 2] = az;
        }
        /* compare against the LIVE rig array */
        const int *live = (const int *)lila_array_ptr((unsigned)rig);
        int ok = 1;
        for (int i = 0; i < 18; i++) if (live[i] != want[i]) {
            ok = 0;
            printf("    frame %d cell %d: live %d, derived %d\n", F, i, live[i], want[i]);
            break;
        }
        char what[96];
        static const char *tags[6] = { "t=0 (the bind pose, k=0, a=0)",
                                       "t=0.5s (the mid-span nlerp)",
                                       "t=1s (keyframe 1 exact: 90 deg)",
                                       "t=1.5s (nlerp 90->180 + tr lerp)",
                                       "t=2s (keyframe 2 exact: 180 deg)",
                                       "t=2.5s (the HOLD past the last key)" };
        snprintf(what, sizeof what, "frame %d, %s — posed cells exact", F, tags[fi]);
        chk(ok, what);
    }

    printf(fails ? "CLIPWALK PROBE: %d FAILURES\n" : "CLIPWALK PROBE: ALL GREEN\n", fails);
    return fails ? 1 : 0;
}
