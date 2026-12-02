// Texture memory control for the Zink backend. The normal path gets this from gl4es (LIBGL_SHRINK) and glshim (ASTC); Zink bypasses
// both, so uploads are intercepted here: big RGBA8 textures are halved (shrink mode 7: only dimensions over 512, even sizes, with data) and
// then compressed to ASTC 4x4 with the same encoder and disk cache as glshim. Anything unusual is passed straight to Mesa.
#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#include "zr.h"

typedef unsigned int GLenum, GLuint; typedef int GLint, GLsizei;
extern size_t zo_astc_size(unsigned w, unsigned h, unsigned block);
extern int zo_astc_compress(const uint8_t *pixels, unsigned w, unsigned h, int bgra, unsigned block, float quality, uint8_t *out);
// Mesa's real entry points (trampolines generated in glzink.c)
extern void zr_glTexImage2D(void), zr_glTexSubImage2D(void), zr_glCopyTexSubImage2D(void), zr_glGenerateMipmap(void), zr_glDeleteTextures(void), zr_glTexParameteri(void), zr_glTexParameterf(void);
extern void glGetIntegerv(GLenum, GLint *); extern void glCompressedTexImage2D(GLenum, GLint, GLenum, GLsizei, GLsizei, GLint, GLsizei, const void *);
extern void glTexParameteri(GLenum, GLenum, GLint); extern void glGetTexParameteriv(GLenum, GLenum, GLint *); extern const unsigned char *glGetString(GLenum);
typedef void (*TexImage2DFn)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *);
typedef void (*TexSubImage2DFn)(GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *);
typedef void (*CopyTexSubFn)(GLenum, GLint, GLint, GLint, GLint, GLint, GLsizei, GLsizei);
typedef void (*GenMipFn)(GLenum); typedef void (*DelTexFn)(GLsizei, const GLuint *); typedef void (*TexParamiFn)(GLenum, GLenum, GLint); typedef void (*TexParamfFn)(GLenum, GLenum, float);

// per-texture state: 1 = shrunk (stored at half size), 2 = ASTC (stored compressed, static)
static NSMutableDictionary<NSNumber *, NSNumber *> *g_state; static NSLock *g_lock;
static int g_min = -1, g_shrink, g_cacheOn = -1, g_supported = -1; static unsigned g_block = 4; static float g_quality = 10.0f;
static NSString *g_cacheDir; static dispatch_queue_t g_writeQ;
static int g_count, g_hits, g_misses, g_shrunk, g_dropLog; static double g_savedMB, g_encT;
typedef struct { char magic[4]; uint32_t w, h, block, len; } CacheHdr;

static void tex_init(void) {
    if (g_min >= 0) return;
    g_lock = [NSLock new]; g_state = [NSMutableDictionary new];
    const char *e = getenv("ZOMIOS_ASTC"); g_min = e ? atoi(e) : 0;
    const char *sh = getenv("LIBGL_SHRINK"); g_shrink = sh ? atoi(sh) : 0;
    const char *q = getenv("ZOMIOS_ASTC_QUALITY"); if (q) g_quality = (float)atof(q);
    const char *dir = getenv("ZOMIOS_CACHE_DIR");
    g_cacheOn = g_min > 0 && dir != NULL;
    if (g_cacheOn) { g_cacheDir = [NSString stringWithUTF8String:dir]; [[NSFileManager defaultManager] createDirectoryAtPath:g_cacheDir withIntermediateDirectories:YES attributes:nil error:nil]; g_writeQ = dispatch_queue_create("zomios.zink.astc.write", DISPATCH_QUEUE_SERIAL); }
    fprintf(stderr, "[glzink] texture layer: ASTC min %d, shrink mode %d, disk cache %s\n", g_min, g_shrink, g_cacheOn ? "on" : "off");
}
static int tstate(GLuint t) { [g_lock lock]; int s = [g_state[@(t)] intValue]; [g_lock unlock]; return s; }
static void tset(GLuint t, int s) { [g_lock lock]; if (s) g_state[@(t)] = @(s); else [g_state removeObjectForKey:@(t)]; [g_lock unlock]; }
static GLuint bound2D(void) { GLint t = 0; glGetIntegerv(0x8069, &t); return (GLuint)t; }
static int simple_unpack(void) { GLint pbo = 0, rl = 0, al = 4; glGetIntegerv(0x88EF, &pbo); glGetIntegerv(0x0CF2, &rl); glGetIntegerv(0x0CF5, &al); return !pbo && !rl; }

static void hash128(const uint8_t *p, size_t n, uint64_t seed, uint64_t out[2]) {
    uint64_t h1 = seed ^ 0x9E3779B97F4A7C15ULL, h2 = (seed + 0xC2B2AE3D27D4EB4FULL) * 0x165667B19E3779F9ULL; size_t i = 0;
    for (; i + 16 <= n; i += 16) {
        uint64_t a, b; memcpy(&a, p + i, 8); memcpy(&b, p + i + 8, 8);
        h1 = (h1 ^ a) * 0x9FB21C651E98DF25ULL; h1 ^= h1 >> 29; h1 += b;
        h2 = (h2 ^ b) * 0xC2B2AE3D27D4EB4FULL; h2 ^= h2 >> 32; h2 += a * 0x165667B19E3779F9ULL;
    }
    uint64_t tail = 0; for (; i < n; i++) tail = (tail << 8) | p[i];
    h1 ^= tail; h2 += tail * 0x9FB21C651E98DF25ULL; h1 ^= (uint64_t)n; h2 ^= (uint64_t)n << 1;
    h1 ^= h1 >> 32; h1 *= 0xD6E8FEB86659FD93ULL; h1 ^= h1 >> 32; h2 ^= h2 >> 29; h2 *= 0x94D049BB133111EBULL; h2 ^= h2 >> 32;
    out[0] = h1 ^ (h2 >> 7); out[1] = h2 ^ (h1 << 5);
}
static NSString *cache_path(const uint64_t k[2]) { return [g_cacheDir stringByAppendingFormat:@"/%016llx%016llx_%u.astc", (unsigned long long)k[0], (unsigned long long)k[1], g_block]; }   // same files as glshim's cache
static BOOL cache_read(const uint64_t k[2], unsigned w, unsigned h, size_t len, uint8_t *out) {
    FILE *f = fopen(cache_path(k).fileSystemRepresentation, "rb"); if (!f) return NO;
    CacheHdr hd; BOOL ok = fread(&hd, sizeof hd, 1, f) == 1 && memcmp(hd.magic, "ZAS1", 4) == 0 && hd.w == w && hd.h == h && hd.block == g_block && hd.len == len && fread(out, 1, len, f) == len;
    fclose(f); return ok;
}
static void cache_write(const uint64_t k[2], unsigned w, unsigned h, const uint8_t *blob, size_t len) {
    NSData *d = [NSData dataWithBytes:blob length:len]; NSString *path = cache_path(k);
    dispatch_async(g_writeQ, ^{
        NSString *tmp = [path stringByAppendingString:@".tmp"]; FILE *f = fopen(tmp.fileSystemRepresentation, "wb"); if (!f) return;
        CacheHdr hd = {{'Z', 'A', 'S', '1'}, w, h, g_block, (uint32_t)len};
        BOOL ok = fwrite(&hd, sizeof hd, 1, f) == 1 && fwrite(d.bytes, 1, len, f) == len; fclose(f);
        if (ok) rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation); else unlink(tmp.fileSystemRepresentation);
    });
}
static int astc_ok(void) {
    if (g_supported < 0) { const char *e = (const char *)glGetString(0x1F03); g_supported = e && strstr(e, "GL_KHR_texture_compression_astc_ldr") != NULL; fprintf(stderr, "[glzink] ASTC LDR %s by the driver\n", g_supported ? "advertised" : "NOT advertised"); }
    return g_supported;
}
// 2x2 box average, RGBA/BGRA alike (channels are averaged independently)
static uint8_t *halve(const uint8_t *s, int w, int h) {
    int w2 = w / 2, h2 = h / 2; uint8_t *o = malloc((size_t)w2 * h2 * 4); if (!o) return NULL;
    for (int y = 0; y < h2; y++) for (int x = 0; x < w2; x++) {
        const uint8_t *a = s + ((size_t)(2 * y) * w + 2 * x) * 4, *b = a + 4, *c = a + (size_t)w * 4, *d = c + 4; uint8_t *p = o + ((size_t)y * w2 + x) * 4;
        for (int k = 0; k < 4; k++) p[k] = (uint8_t)((a[k] + b[k] + c[k] + d[k] + 2) >> 2);
    }
    return o;
}
static int should_shrink(int w, int h) {
    if (g_shrink == 0) return 0;
    if (g_shrink == 1) return w > 1 && h > 1 && !(w & 1) && !(h & 1);
    return !(w & 1) && !(h & 1) && ((w > 512 && h > 8) || (h > 512 && w > 8));      // modes 2/7: only over 512, never for empty textures
}

void glTexImage2D(GLenum target, GLint level, GLint ifmt, GLsizei w, GLsizei h, GLint border, GLenum format, GLenum type, const void *px) {
    tex_init();
    TexImage2DFn real = (TexImage2DFn)zr_glTexImage2D;
    if (target != 0x0DE1) { real(target, level, ifmt, w, h, border, format, type, px); return; }
    GLuint tex = bound2D();
    int st = tex ? tstate(tex) : 0;
    if (st == 2 && level > 0) { if (g_dropLog++ < 5) fprintf(stderr, "[glzink] ASTC: dropped mip level %d upload for compressed texture %u\n", level, tex); return; }
    if (level == 0 && st) tset(tex, 0);                      // redefined: starts over
    BOOL fmtOK = (format == 0x1908 || format == 0x80E1) && (ifmt == 0x1908 || ifmt == 0x8058 || ifmt == 0x80E1) && type == 0x1401;
    if (level == 0 && px && border == 0 && fmtOK && tex && simple_unpack() && (g_shrink || g_min > 0)) {
        uint8_t *tmp = NULL; const uint8_t *src = px; int sw = w, sh = h, state = 0;
        if (should_shrink(w, h)) { tmp = halve(px, w, h); if (tmp) { src = tmp; sw = w / 2; sh = h / 2; state = 1; g_shrunk++; } }
        if (g_min > 0 && sw >= g_min && sh >= g_min && astc_ok()) {
            static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
            double t0 = (double)mach_absolute_time();
            size_t len = zo_astc_size(sw, sh, g_block); uint8_t *out = malloc(len); uint64_t key[2] = {0, 0}; BOOL cached = NO, ok = NO;
            if (out && g_cacheOn) { hash128(src, (size_t)sw * sh * 4, ((uint64_t)g_block << 40) ^ ((uint64_t)(g_quality * 16) << 16) ^ (format == 0x80E1) ^ 0x5A5A0001ULL, key); cached = cache_read(key, sw, sh, len, out); }
            if (cached) { ok = YES; g_hits++; }
            else if (out) { ok = zo_astc_compress(src, sw, sh, format == 0x80E1, g_block, g_quality, out); if (ok) { g_misses++; if (g_cacheOn) cache_write(key, sw, sh, out, len); } }
            if (out && ok) {
                glCompressedTexImage2D(0x0DE1, 0, 0x93B0, sw, sh, 0, (GLsizei)len, out);
                glTexParameteri(0x0DE1, 0x813D, 0);                 // GL_TEXTURE_MAX_LEVEL 0: no mip chain exists for a compressed texture
                GLint mf = 0; glGetTexParameteriv(0x0DE1, 0x2801, &mf);
                if (mf >= 0x2700 && mf <= 0x2703) glTexParameteri(0x0DE1, 0x2801, (mf == 0x2700 || mf == 0x2702) ? 0x2600 : 0x2601);
                tset(tex, 2);
                double ms = ((double)mach_absolute_time() - t0) * tb.numer / tb.denom / 1e6; if (!cached) g_encT += ms / 1000.0;
                g_savedMB += (double)w * h * 4 / 1048576.0 - (double)len / 1048576.0; g_count++;
                if (g_count <= 6 || g_count % 100 == 0)
                    fprintf(stderr, "[glzink] ASTC #%d tex %u: %dx%d -> %dx%d %.2f MB in %.0f ms (%s) | %d cached, %d encoded, %d shrunk, saved %.0f MB, encode %.1f s\n", g_count, tex, w, h, sw, sh, (double)len / 1048576.0, ms, cached ? "cache hit" : "encoded", g_hits, g_misses, g_shrunk, g_savedMB, g_encT);
                free(out); free(tmp); return;
            }
            free(out);
        }
        if (state == 1) { real(target, level, ifmt, sw, sh, border, format, type, src); tset(tex, 1); free(tmp); return; }
        free(tmp);
    }
    real(target, level, ifmt, w, h, border, format, type, px);
}
void glTexSubImage2D(GLenum target, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *px) {
    tex_init();
    if (target == 0x0DE1 && g_state.count) {
        GLuint tex = bound2D(); int st = tstate(tex);
        if (st == 2) { if (g_dropLog++ < 8) fprintf(stderr, "[glzink] ASTC: DROPPED glTexSubImage2D on compressed texture %u (%dx%d at %d,%d)\n", tex, w, h, x, y); return; }
        if (st == 1 && level == 0) {
            BOOL fmtOK = (format == 0x1908 || format == 0x80E1) && type == 0x1401 && px && simple_unpack();
            if (fmtOK && !(x & 1) && !(y & 1) && !(w & 1) && !(h & 1)) { uint8_t *t = halve(px, w, h); if (t) { ((TexSubImage2DFn)zr_glTexSubImage2D)(target, level, x / 2, y / 2, w / 2, h / 2, format, type, t); free(t); return; } }
            if (g_dropLog++ < 8) fprintf(stderr, "[glzink] shrunk texture %u: skipped glTexSubImage2D (%dx%d at %d,%d)\n", tex, w, h, x, y);
            return;
        }
    }
    ((TexSubImage2DFn)zr_glTexSubImage2D)(target, level, x, y, w, h, format, type, px);
}
void glCopyTexSubImage2D(GLenum target, GLint level, GLint xo, GLint yo, GLint x, GLint y, GLsizei w, GLsizei h) {
    if (target == 0x0DE1 && g_state.count && tstate(bound2D())) return;
    ((CopyTexSubFn)zr_glCopyTexSubImage2D)(target, level, xo, yo, x, y, w, h);
}
void glGenerateMipmap(GLenum target) {
    if (target == 0x0DE1 && g_state.count && tstate(bound2D()) == 2) return;
    ((GenMipFn)zr_glGenerateMipmap)(target);
}
void glDeleteTextures(GLsizei n, const GLuint *ids) {
    if (g_state.count && n > 0 && ids) { [g_lock lock]; for (GLsizei i = 0; i < n; i++) [g_state removeObjectForKey:@(ids[i])]; [g_lock unlock]; }
    ((DelTexFn)zr_glDeleteTextures)(n, ids);
}
void glTexParameteri(GLenum target, GLenum pname, GLint param) {
    if (target == 0x0DE1 && pname == 0x2801 && param >= 0x2700 && param <= 0x2703 && g_state.count && tstate(bound2D()) == 2) param = (param == 0x2700 || param == 0x2702) ? 0x2600 : 0x2601;
    ((TexParamiFn)zr_glTexParameteri)(target, pname, param);
}
void glTexParameterf(GLenum target, GLenum pname, float param) {
    int ip = (int)param;
    if (target == 0x0DE1 && pname == 0x2801 && ip >= 0x2700 && ip <= 0x2703 && g_state.count && tstate(bound2D()) == 2) param = (ip == 0x2700 || ip == 0x2702) ? 0x2600 : 0x2601;
    ((TexParamfFn)zr_glTexParameterf)(target, pname, param);
}
