/* multirig_probe.c — the v62 multi-mesh SKINNED selection SDK proof (the
 * consumer-surface backlog's head after v61: the per-mesh skin).
 *
 * THE CLAIM: ONE sealed .lilapak forged from ONE multi-skin glTF carries
 * TWO rigs — MESH#0 + RIG1#0 (the arm's, rigged by skin 1: si != 0, the
 * retired "only skin 0" pin) and MESH#1 + RIG1#1 (the leg's, rigged by
 * skin 0) — and the ENGINE's raw region API serves BOTH with zero new
 * engine surface (the runtime still parses MESH regions only; RIG1
 * rides as sealed + sha256-locked regions). Proven against the COMMITTED
 * liblila_c.so:
 *
 *   1. THE REGION TABLE — 5 regions: LMAN#0, MESH#0, RIG1#0, MESH#1,
 *      RIG1#1 (the pairing law at BOTH ordinals; mesh_count == 2 — the
 *      runtime skips the rigs).
 *   2. THE ARM RIG == THE v61 RIG (the emergent cross-check): 'arm' from
 *      the multi file carries the SAME geometry + skin content as v61's
 *      rigstrip, so its chassis is the v61 table verbatim (3 joints,
 *      parents [-1, 0, 1], the IBM translations, the influence rows with
 *      the residual-absorption thirds [84, 84, 88]). The skin INDEX (1)
 *      appears nowhere in the bytes.
 *   3. THE LEG RIG (the per-mesh resolution's content pin): 1 joint (the
 *      foot), parent [-1], the DISTINCT translation IBM (0, 0, -4) in
 *      cells 12/13/14, rest TR (0, 0, 4) — the foot's own rest
 *      translation — and 6 rigid influence rows (cell 256).
 *   4. THE CROSS-SECTION LAW at BOTH ordinals: RIG1#i.vert_count ==
 *      MESH#i.vert_count, read from both regions' own headers.
 *   5. THE LOUD CONTRACT — a tampered RIG1#1 payload refuses the whole
 *      load (-8, BY NAME); a failed load installs NOTHING.
 *
 * Build+run from the repo root (the v62 negtest calls this):
 *   cc -O2 -o /tmp/multirig_probe scripts/multirig_probe.c -ldl \
 *     && /tmp/multirig_probe . demo/forge_multirig/game.lilapak
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>

typedef int (*i32_fn)(void);
typedef int (*pak_load_fn)(const unsigned char *, size_t);
typedef void (*clear_fn)(void);
typedef int (*pak_region_fn)(uint32_t, unsigned char *, uint32_t *, uint32_t *);
typedef int (*errname_fn)(int32_t, char *, uint32_t);
typedef const unsigned char *(*ptr_fn_u32)(uint32_t);

static int fails = 0;
static int checks = 0;

static void chk(int cond, const char *what, ...) {
    checks++;
    if (!cond) {
        printf("  FAIL: ");
        va_list ap;
        va_start(ap, what);
        vprintf(what, ap);
        va_end(ap);
        printf("\n");
        fails++;
    } else {
        printf("  ok: ");
        va_list ap;
        va_start(ap, what);
        vprintf(what, ap);
        va_end(ap);
        printf("\n");
    }
}

static unsigned char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return NULL; }
    /* 16-byte aligned (the pointer-overlay contract) */
    unsigned char *buf = aligned_alloc(16, ((size_t)n + 15) & ~(size_t)15);
    if (!buf || fread(buf, 1, (size_t)n, f) != (size_t)n) {
        fclose(f); free(buf); return NULL;
    }
    fclose(f);
    *out_len = (size_t)n;
    return buf;
}

static uint32_t u32le(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static int32_t i32le(const unsigned char *p) {
    return (int32_t)u32le(p);
}
static uint16_t u16le(const unsigned char *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}
static int16_t i16le(const unsigned char *p) {
    return (int16_t)u16le(p);
}
static float f32le(const unsigned char *p) {
    float f;
    memcpy(&f, p, 4);
    return f;
}

/* the hand-derived expectations — the ARM tables are v61's verbatim (the
 * 'arm' selection carries the same geometry + skin content; the pure
 * regen --check pins the byte-level v61 equivalence independently) */
static const float ARM_SRC_POS[8][3] = {
    {0, 0, 0}, {4, 0, 0}, {8, 0, 0}, {0, 4, 0},
    {4, 4, 0}, {8, 4, 0}, {2, 8, 0}, {6, 8, 0},
};
static const int ARM_WANT_J[8][4] = {
    {0, 2, 2, 2}, {0, 1, 2, 2}, {0, 1, 2, 2}, {2, 0, 1, 2},
    {1, 2, 2, 2}, {2, 2, 2, 2}, {0, 2, 2, 2}, {1, 2, 2, 2},
};
static const int ARM_WANT_W[8][4] = {
    {256, 0, 0, 0}, {128, 128, 0, 0}, {84, 84, 88, 0}, {88, 84, 84, 0},
    {128, 128, 0, 0}, {256, 0, 0, 0}, {64, 192, 0, 0}, {256, 0, 0, 0},
};

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *pak_rel = argc > 2 ? argv[2] : "demo/forge_multirig/game.lilapak";
    char so[512], pak_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(pak_path, sizeof pak_path, "%s/%s", root, pak_rel);

    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    pak_load_fn pak_load = (pak_load_fn)dlsym(h, "lila_pak_load");
    clear_fn pak_clear = (clear_fn)dlsym(h, "lila_pak_clear");
    i32_fn region_count = (i32_fn)dlsym(h, "lila_pak_region_count");
    pak_region_fn pak_region = (pak_region_fn)dlsym(h, "lila_pak_region");
    ptr_fn_u32 region_ptr = (ptr_fn_u32)dlsym(h, "lila_pak_region_ptr");
    i32_fn mesh_count = (i32_fn)dlsym(h, "lila_pak_mesh_count");
    typedef int (*u32_i32_fn)(uint32_t);
    u32_i32_fn mesh_vert_count = (u32_i32_fn)dlsym(h, "lila_pak_mesh_vert_count");
    u32_i32_fn mesh_tri_count = (u32_i32_fn)dlsym(h, "lila_pak_mesh_tri_count");
    ptr_fn_u32 mesh_verts = (ptr_fn_u32)dlsym(h, "lila_pak_mesh_verts");
    typedef int (*bbox_fn)(uint32_t, float *, float *);
    bbox_fn mesh_bbox = (bbox_fn)dlsym(h, "lila_pak_mesh_bbox");
    errname_fn errname = (errname_fn)dlsym(h, "lila_pak_error_name");
    if (!pak_load || !pak_clear || !region_count || !pak_region || !region_ptr ||
        !mesh_count || !mesh_vert_count || !mesh_tri_count || !mesh_verts ||
        !mesh_bbox || !errname) {
        printf("dlsym failed\n");
        return 2;
    }

    size_t pak_len = 0;
    unsigned char *pak = read_file(pak_path, &pak_len);
    if (!pak) { printf("cannot read %s\n", pak_path); return 2; }

    printf("== the load + the region table (TWO rigs, ONE pak) ==\n");
    int rc = pak_load(pak, pak_len);
    chk(rc == 5, "lila_pak_load returns the region count (5), got %d", rc);
    int n = region_count();
    chk(n == 5, "region_count == 5 (LMAN + MESH#0 + RIG1#0 + MESH#1 + RIG1#1)");
    unsigned char tag[4];
    uint32_t idx, len;
    const unsigned char *mesh0 = NULL, *rig0 = NULL, *mesh1 = NULL, *rig1 = NULL;
    size_t mesh0_len = 0, rig0_len = 0, mesh1_len = 0, rig1_len = 0;
    for (int i = 0; i < n; i++) {
        rc = pak_region((uint32_t)i, tag, &idx, &len);
        chk(rc == 0, "pak_region(%d) served", i);
        const unsigned char *p = region_ptr((uint32_t)i);
        chk(p != NULL, "region_ptr(%d) served", i);
        if (i == 0) {
            chk(memcmp(tag, "LMAN", 4) == 0 && idx == 0, "region 0 = LMAN#0");
        } else if (i == 1) {
            chk(memcmp(tag, "MESH", 4) == 0 && idx == 0, "region 1 = MESH#0 (the arm)");
            mesh0 = p; mesh0_len = len;
        } else if (i == 2) {
            chk(memcmp(tag, "RIG1", 4) == 0 && idx == 0,
                "region 2 = RIG1#0 — THE PAIRING LAW at ordinal 0 (the arm's rig, resolved by skin 1)");
            rig0 = p; rig0_len = len;
        } else if (i == 3) {
            chk(memcmp(tag, "MESH", 4) == 0 && idx == 1, "region 3 = MESH#1 (the leg)");
            mesh1 = p; mesh1_len = len;
        } else if (i == 4) {
            chk(memcmp(tag, "RIG1", 4) == 0 && idx == 1,
                "region 4 = RIG1#1 — THE PAIRING LAW at ordinal 1 (the leg's rig, resolved by skin 0)");
            rig1 = p; rig1_len = len;
        }
    }
    chk(mesh_count() == 2, "mesh_count == 2 (both MESH regions parse; the RIG1s are skipped — zero engine bytes)");
    chk(mesh_vert_count(0) == 8, "MESH#0 vert count == 8 (nothing welds)");
    chk(mesh_tri_count(0) == 6, "MESH#0 tri count == 6");
    chk(mesh_vert_count(1) == 6, "MESH#1 vert count == 6");
    chk(mesh_tri_count(1) == 4, "MESH#1 tri count == 4");

    printf("== the ARM rig (skin 1 of 2 — si != 0, the v61 table verbatim) ==\n");
    chk(mesh0_len >= 36 && memcmp(mesh0, "FGM1", 4) == 0, "MESH#0 FGM1 magic");
    uint32_t nv_mesh0 = u32le(mesh0 + 4);
    chk(nv_mesh0 == 8, "FGM1#0 header vert count == 8");
    chk(rig0_len >= 12 && memcmp(rig0, "RIG1", 4) == 0, "RIG1#0 magic");
    uint32_t nj0 = u32le(rig0 + 4);
    uint32_t nv_rig0 = u32le(rig0 + 8);
    chk(nj0 == 3, "arm joint count == 3 (skin 1's 3-joint chain)");
    chk(nv_rig0 == nv_mesh0, "THE CROSS-SECTION LAW at ordinal 0: RIG1#0.vert_count == MESH#0.vert_count");
    chk(rig0_len == 396, "RIG1#0 exact length 396B (the v61 rig — the emergent cross-check)");
    const unsigned char *o = rig0 + 12;
    chk(i32le(o) == -1 && i32le(o + 4) == 0 && i32le(o + 8) == 1,
        "arm parents == [-1, 0, 1] (the parents-first chain)");
    o += 12;
    const float ibm_want[3][3] = {
        {0, 0, 0},    /* node0 root: identity */
        {-2, 0, 0},   /* node1: translate(-2,0,0) */
        {-2, -2, 0},  /* node2: translate(-2,-2,0) */
    };
    for (int j = 0; j < 3; j++) {
        const unsigned char *m = o + 64 * j;
        chk(f32le(m) == 1.0f && f32le(m + 20) == 1.0f && f32le(m + 40) == 1.0f && f32le(m + 60) == 1.0f,
            "arm IBM %d rotation block is identity (cells 0/5/10/15)", j);
        chk(f32le(m + 48) == ibm_want[j][0] && f32le(m + 52) == ibm_want[j][1] &&
                f32le(m + 56) == ibm_want[j][2],
            "arm IBM %d translation in cells 12/13/14 (column-major, no transpose)", j);
    }
    o += 3 * 64;
    const float rtr_want[3][3] = {{0, 0, 0}, {2, 0, 0}, {0, 2, 0}};
    for (int j = 0; j < 3; j++) {
        chk(f32le(o + 12 * j) == rtr_want[j][0] && f32le(o + 12 * j + 4) == rtr_want[j][1] &&
                f32le(o + 12 * j + 8) == rtr_want[j][2],
            "arm rest TR %d", j);
    }
    o += 3 * 12;
    for (int j = 0; j < 3; j++) {
        chk(f32le(o + 16 * j) == 0 && f32le(o + 16 * j + 4) == 0 && f32le(o + 16 * j + 8) == 0 &&
                f32le(o + 16 * j + 12) == 1,
            "arm rest RQ %d == (0,0,0,1)", j);
    }
    o += 3 * 16;
    chk((size_t)(o - rig0) + nv_rig0 * 12 == rig0_len, "RIG1#0 exact length (the trailer-free layout)");
    /* the influence rows, paired to the packed verts by dequantized
     * identification (the v61 recipe; the skin INDEX rides nothing) */
    float bb_min[3], bb_ext[3];
    chk(mesh_bbox(0, bb_min, bb_ext) == 0, "lila_pak_mesh_bbox(0) served");
    const unsigned char *verts0 = mesh_verts(0);
    chk(verts0 != NULL, "mesh_verts(0) served");
    for (uint32_t i = 0; i < nv_rig0; i++) {
        const unsigned char *row = o + 12 * i;
        const unsigned char *v = verts0 + 12 * i;
        float p[3];
        int16_t q[3] = {i16le(v), i16le(v + 2), i16le(v + 4)};
        for (int k = 0; k < 3; k++)
            p[k] = bb_min[k] + (float)q[k] / 32767.0f * bb_ext[k];
        int best = -1;
        float bestd = 1e9;
        for (int s = 0; s < 8; s++) {
            float d = 0;
            for (int k = 0; k < 3; k++) {
                float dd = p[k] - ARM_SRC_POS[s][k];
                d += dd * dd;
            }
            if (d < bestd) { bestd = d; best = s; }
        }
        chk(bestd < 1e-3, "arm packed vert %u identified (src v%d, err %.2e)", i, best, bestd);
        int jj[4] = {row[0], row[1], row[2], row[3]};
        int ww[4] = {u16le(row + 4), u16le(row + 6), u16le(row + 8), u16le(row + 10)};
        int ok = 1;
        for (int k = 0; k < 4; k++) {
            if (jj[k] != ARM_WANT_J[best][k] || ww[k] != ARM_WANT_W[best][k]) ok = 0;
        }
        chk(ok, "arm row %u (src v%d) == the v61 hand-derived influence (%d,%d,%d,%d | %d,%d,%d,%d)",
            i, best, jj[0], jj[1], jj[2], jj[3], ww[0], ww[1], ww[2], ww[3]);
        chk(ww[0] + ww[1] + ww[2] + ww[3] == 256, "arm row %u sums to 256 EXACT", i);
    }

    printf("== the LEG rig (skin 0 of 2 — the per-mesh resolution's content pin) ==\n");
    chk(mesh1_len >= 36 && memcmp(mesh1, "FGM1", 4) == 0, "MESH#1 FGM1 magic");
    uint32_t nv_mesh1 = u32le(mesh1 + 4);
    chk(nv_mesh1 == 6, "FGM1#1 header vert count == 6");
    chk(rig1_len >= 12 && memcmp(rig1, "RIG1", 4) == 0, "RIG1#1 magic");
    uint32_t nj1 = u32le(rig1 + 4);
    uint32_t nv_rig1 = u32le(rig1 + 8);
    chk(nj1 == 1, "leg joint count == 1 (skin 0's single foot joint — a genuinely different rig)");
    chk(nv_rig1 == nv_mesh1, "THE CROSS-SECTION LAW at ordinal 1: RIG1#1.vert_count == MESH#1.vert_count");
    chk(nj0 != nj1, "the two rigs are genuinely different (3 joints vs 1)");
    const unsigned char *l = rig1 + 12;
    chk(i32le(l) == -1, "leg parent == [-1] (the foot is a root)");
    l += 4;
    /* the chassis pads parent rows to 4B alignment? NO — the RIG1 layout
     * is joint_count x i32 parents then joint_count x 64B IBMs; with ONE
     * joint the IBM starts right after the single parent row */
    chk(f32le(l) == 1.0f && f32le(l + 20) == 1.0f && f32le(l + 40) == 1.0f && f32le(l + 60) == 1.0f,
        "leg IBM rotation block is identity (cells 0/5/10/15)");
    chk(f32le(l + 48) == 0.0f && f32le(l + 52) == 0.0f && f32le(l + 56) == -4.0f,
        "leg IBM translation == (0, 0, -4) in cells 12/13/14 — skin 0's DISTINCT bind (never the identity, never the arm's)");
    l += 64;
    chk(f32le(l) == 0.0f && f32le(l + 4) == 0.0f && f32le(l + 8) == 4.0f,
        "leg rest TR == (0, 0, 4) — the foot's own rest translation");
    l += 12;
    chk(f32le(l) == 0 && f32le(l + 4) == 0 && f32le(l + 8) == 0 && f32le(l + 12) == 1,
        "leg rest RQ == (0,0,0,1)");
    l += 16;
    chk((size_t)(l - rig1) + nv_rig1 * 12 == rig1_len, "RIG1#1 exact length 180B (the trailer-free layout)");
    for (uint32_t i = 0; i < nv_rig1; i++) {
        const unsigned char *row = l + 12 * i;
        int jj[4] = {row[0], row[1], row[2], row[3]};
        int ww[4] = {u16le(row + 4), u16le(row + 6), u16le(row + 8), u16le(row + 10)};
        chk(jj[0] == 0 && jj[1] == 0 && jj[2] == 0 && jj[3] == 0,
            "leg row %u rigid on slot 0 (the foot)", i);
        chk(ww[0] == 256 && ww[1] == 0 && ww[2] == 0 && ww[3] == 0,
            "leg row %u weight cell 256 (the u16-width reason)", i);
        chk(ww[0] + ww[1] + ww[2] + ww[3] == 256, "leg row %u sums to 256 EXACT", i);
    }

    printf("== the loud contract (the tamper refusal on the SECOND rig) ==\n");
    /* flip one byte inside the RIG1#1 region of a COPY — the per-region
     * sha256 lock must refuse the WHOLE load, by name */
    unsigned char *tampered = malloc(pak_len);
    memcpy(tampered, pak, pak_len);
    /* region 4's payload offset: read from the TOC (row 4 at 48 + 4*48) */
    uint32_t roff = u32le(pak + 48 + 4 * 48 + 8);
    tampered[roff + 20] ^= 0xFF;
    rc = pak_load(tampered, pak_len);
    chk(rc == -8, "a tampered RIG1#1 payload refuses the load (-8), got %d", rc);
    char nm[128];
    errname(-8, nm, sizeof nm);
    chk(strstr(nm, "digest") != NULL, "the error renders BY NAME: %s", nm);
    chk(region_count() == -1, "a failed load installs NOTHING");
    free(tampered);
    /* the clean reload restores */
    rc = pak_load(pak, pak_len);
    chk(rc == 5, "the clean reload restores the views (5 regions)");
    pak_clear();

    free(pak);
    printf("multirig_probe: %d checks, %d failures\n", checks, fails);
    return fails ? 1 : 0;
}
