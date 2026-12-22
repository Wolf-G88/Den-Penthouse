// Thin C wrapper around the vendored stb headers, so Zig only sees six functions.
#include <stdlib.h>
#include <string.h>
#include <math.h>
#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_ONLY_GIF
#define STBI_ONLY_BMP
#define STBI_MAX_DIMENSIONS 20000
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#include "stb_image.h"

void *ph_font(const unsigned char *data) {
    stbtt_fontinfo *f = malloc(sizeof *f);
    int off = stbtt_GetFontOffsetForIndex(data, 0);
    if (!f || off < 0 || !stbtt_InitFont(f, data, off)) { free(f); return 0; }
    return f;
}
int ph_glyph(void *f, int cp) { return stbtt_FindGlyphIndex(f, cp); }
float ph_scale(void *f, float px) { return stbtt_ScaleForMappingEmToPixels(f, px); }
void ph_vmetrics(void *f, int *asc, int *desc) { int g; stbtt_GetFontVMetrics(f, asc, desc, &g); }
int ph_advance(void *f, int g) { int a, l; stbtt_GetGlyphHMetrics(f, g, &a, &l); return a; }
unsigned char *ph_bitmap(void *f, float s, float sub, int g, int *w, int *h, int *x, int *y) {
    return stbtt_GetGlyphBitmapSubpixel(f, s, s, sub, 0, g, w, h, x, y);
}
unsigned char *ph_image(const unsigned char *d, int n, int *w, int *h) { int c; return stbi_load_from_memory(d, n, w, h, &c, 4); }
int ph_image_info(const unsigned char *d, int n, int *w, int *h) { int c; return stbi_info_from_memory(d, n, w, h, &c); }
void ph_free(void *p) { free(p); }

#define STB_IMAGE_WRITE_STATIC
#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_WRITE_NO_STDIO
#include "stb_image_write.h"
typedef struct { unsigned char *p; int n, cap; } ph_buf;
static void ph_put(void *c, void *d, int n) {
    ph_buf *b = c;
    if (b->n + n > b->cap) {
        int cap = (b->n + n) * 2;
        unsigned char *q = realloc(b->p, cap);
        if (!q) return;
        b->p = q; b->cap = cap;
    }
    memcpy(b->p + b->n, d, n); b->n += n;
}
// Opaque pictures become JPEG, ones with transparency PNG.
unsigned char *ph_encode(const unsigned char *rgba, int w, int h, int alpha, int *n) {
    ph_buf b = {0};
    int ok = alpha ? stbi_write_png_to_func(ph_put, &b, w, h, 4, rgba, w * 4) : stbi_write_jpg_to_func(ph_put, &b, w, h, 4, rgba, 85);
    if (!ok) { free(b.p); return 0; }
    *n = b.n;
    return b.p;
}
