// array_dump.c — one-shot: load a cart, print the array table (id, cells,
// first cells) — the probe-authoring instrument for fixture layouts.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

typedef int (*i32_fn)(void);
typedef int (*cells_fn)(unsigned);
typedef const unsigned char *(*ptr_fn)(unsigned);

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s <liblila_c.so> <cart.libyte>\n", argv[0]); return 2; }
    void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    int (*init)(const void *, unsigned) = dlsym(h, "lila_init");
    i32_fn acount = dlsym(h, "lila_array_count");
    cells_fn acells = dlsym(h, "lila_array_cells");
    ptr_fn aptr = dlsym(h, "lila_array_ptr");
    void (*frame)(void) = dlsym(h, "lila_frame");
    if (!init || !acount || !acells || !aptr || !frame) { fprintf(stderr, "dlsym incomplete\n"); return 1; }
    FILE *f = fopen(argv[2], "rb");
    if (!f) { perror("cart"); return 1; }
    static unsigned char buf[1 << 20];
    unsigned n = fread(buf, 1, sizeof buf, f);
    fclose(f);
    if (init(buf, n) != 0) { fprintf(stderr, "init_cart failed\n"); return 1; }
    int na = acount();
    printf("array_count = %d\n", na);
    for (int id = 0; id < na; id++) {
        int c = acells((unsigned)id);
        const unsigned char *p = aptr((unsigned)id);
        printf("id %2d: cells %3d  first: ", id, c);
        for (int k = 0; k < c && k < 6; k++) {
            int v = (int)*(const int *)(const void *)(p + (size_t)k * 4);
            printf("%d ", v);
        }
        printf("\n");
    }
    return 0;
}
