// ArchiveCore: see ArchiveCore.h. This file is plain C (kept as .m so that build.sh compiles it with the other sources).
#include "ArchiveCore.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <zlib.h>
#include <bzlib.h>

#define AC_MAX_ENTRIES 100000
#define AC_STREAM_CAP (192ull * 1024ull * 1024ull)   // largest single-file decompression kept in memory

static void seterr(char *err, size_t n, const char *msg) {
    if (err && n) { strncpy(err, msg, n - 1); err[n - 1] = 0; }
}

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint64_t rd64(const uint8_t *p) { return (uint64_t)rd32(p) | ((uint64_t)rd32(p + 4) << 32); }

// ---------------------------------------------------------------- growable output buffer

typedef struct { uint8_t *p; size_t len, cap; uint64_t max; int failed; } Buf;

static int buf_reserve(Buf *b, size_t add) {
    if (b->failed) return 0;
    if (add > b->max || b->len > b->max - add) { b->failed = 1; return 0; }
    size_t need = b->len + add;
    if (need <= b->cap) return 1;
    size_t ncap = b->cap ? b->cap : 4096;
    while (ncap < need) { if (ncap > ((size_t)-1) / 2) { b->failed = 1; return 0; } ncap *= 2; }
    if (ncap > b->max + 16) ncap = (size_t)b->max + 16 > need ? (size_t)b->max + 16 : need;
    uint8_t *np = (uint8_t *)realloc(b->p, ncap ? ncap : 1);
    if (!np) { b->failed = 1; return 0; }
    b->p = np; b->cap = ncap;
    return 1;
}

// ---------------------------------------------------------------- LZMA (from the public specification)

#define LZ_BITS 11
#define LZ_TOTAL (1u << LZ_BITS)
#define LZ_MOVE 5
#define LZ_TOP (1u << 24)

typedef uint16_t Prob;

typedef struct {
    const uint8_t *in, *inEnd;
    uint32_t range, code;
    int bad;   // read past the end of the input
} RC;

typedef struct {
    Prob choice, choice2;
    Prob low[16][8], mid[16][8], high[256];
} LenDec;

typedef struct {
    unsigned lc, lp, pb;
    Prob *lit;               // 0x300 << (lc + lp)
    Prob isMatch[12 << 4], isRep[12], isRepG0[12], isRepG1[12], isRepG2[12], isRep0Long[12 << 4];
    Prob posSlot[4][64], posSpecial[115], align[16];
    LenDec len, repLen;
    unsigned state;
    uint32_t rep0, rep1, rep2, rep3;
} LzmaDec;

static void rc_init(RC *rc, const uint8_t *in, size_t n) {
    rc->in = in; rc->inEnd = in + n; rc->bad = 0; rc->range = 0xFFFFFFFFu; rc->code = 0;
    if (n < 5 || in[0] != 0) { rc->bad = 1; return; }
    rc->code = ((uint32_t)in[1] << 24) | ((uint32_t)in[2] << 16) | ((uint32_t)in[3] << 8) | in[4];
    rc->in += 5;
}

static inline void rc_norm(RC *rc) {
    if (rc->range < LZ_TOP) {
        rc->range <<= 8;
        if (rc->in < rc->inEnd) rc->code = (rc->code << 8) | *rc->in++;
        else { rc->code <<= 8; rc->bad = 1; }
    }
}

static inline unsigned rc_bit(RC *rc, Prob *p) {
    rc_norm(rc);
    uint32_t bound = (rc->range >> LZ_BITS) * *p;
    if (rc->code < bound) { rc->range = bound; *p = (Prob)(*p + ((LZ_TOTAL - *p) >> LZ_MOVE)); return 0; }
    rc->range -= bound; rc->code -= bound; *p = (Prob)(*p - (*p >> LZ_MOVE));
    return 1;
}

static inline uint32_t rc_direct(RC *rc, unsigned nbits) {
    uint32_t r = 0;
    while (nbits--) {
        rc_norm(rc);
        rc->range >>= 1;
        uint32_t t = (rc->code - rc->range) >> 31;   // 1 when code < range (the bit is 0)
        rc->code -= rc->range & (t - 1);
        r = (r << 1) | (1 - t);
    }
    return r;
}

static unsigned bittree(RC *rc, Prob *probs, unsigned nbits) {
    unsigned m = 1;
    for (unsigned i = 0; i < nbits; i++) m = (m << 1) | rc_bit(rc, probs + m);
    return m - (1u << nbits);
}

static unsigned bittree_rev(RC *rc, Prob *probs, unsigned nbits) {
    unsigned m = 1, sym = 0;
    for (unsigned i = 0; i < nbits; i++) { unsigned b = rc_bit(rc, probs + m); m = (m << 1) | b; sym |= b << i; }
    return sym;
}

static unsigned len_decode(RC *rc, LenDec *l, unsigned posState) {
    if (!rc_bit(rc, &l->choice)) return bittree(rc, l->low[posState], 3);
    if (!rc_bit(rc, &l->choice2)) return 8 + bittree(rc, l->mid[posState], 3);
    return 16 + bittree(rc, l->high, 8);
}

static void len_reset(LenDec *l) {
    l->choice = l->choice2 = LZ_TOTAL / 2;
    for (int i = 0; i < 16; i++) for (int j = 0; j < 8; j++) { l->low[i][j] = l->mid[i][j] = LZ_TOTAL / 2; }
    for (int i = 0; i < 256; i++) l->high[i] = LZ_TOTAL / 2;
}

static void lzma_reset_state(LzmaDec *d) {
    size_t nlit = (size_t)0x300 << (d->lc + d->lp);
    for (size_t i = 0; i < nlit; i++) d->lit[i] = LZ_TOTAL / 2;
    for (int i = 0; i < (12 << 4); i++) d->isMatch[i] = d->isRep0Long[i] = LZ_TOTAL / 2;
    for (int i = 0; i < 12; i++) d->isRep[i] = d->isRepG0[i] = d->isRepG1[i] = d->isRepG2[i] = LZ_TOTAL / 2;
    for (int i = 0; i < 4; i++) for (int j = 0; j < 64; j++) d->posSlot[i][j] = LZ_TOTAL / 2;
    for (int i = 0; i < 115; i++) d->posSpecial[i] = LZ_TOTAL / 2;
    for (int i = 0; i < 16; i++) d->align[i] = LZ_TOTAL / 2;
    len_reset(&d->len); len_reset(&d->repLen);
    d->state = 0; d->rep0 = d->rep1 = d->rep2 = d->rep3 = 0;
}

// props byte: (pb * 5 + lp) * 9 + lc
static int lzma_set_props(LzmaDec *d, unsigned propsByte) {
    if (propsByte >= 9 * 5 * 5) return 0;
    unsigned lc = propsByte % 9, rest = propsByte / 9, lp = rest % 5, pb = rest / 5;
    if (lc + lp > 4) return 0;   // LZMA2 limit; plain LZMA streams in 7z stay within it as well
    free(d->lit);
    d->lc = lc; d->lp = lp; d->pb = pb;
    d->lit = (Prob *)malloc(((size_t)0x300 << (lc + lp)) * sizeof(Prob));
    if (!d->lit) return 0;
    lzma_reset_state(d);
    return 1;
}

// Decodes until `want` bytes were produced into out (which already holds out->len bytes of dictionary), or an end marker.
// Returns 0 ok, 1 corrupt data, 2 out of memory / limit. *endMarker set when the end marker was seen.
static int lzma_decode(LzmaDec *d, RC *rc, Buf *out, uint64_t want, int *endMarker) {
    *endMarker = 0;
    size_t start = out->len;
    uint64_t goal = (uint64_t)start + want;
    unsigned pbMask = (1u << d->pb) - 1, lpMask = (1u << d->lp) - 1;
    unsigned state = d->state;
    uint32_t rep0 = d->rep0, rep1 = d->rep1, rep2 = d->rep2, rep3 = d->rep3;
    int rc_status = 0;
    while (out->len < goal) {
        if (rc->bad) { rc_status = 1; break; }
        unsigned posState = (unsigned)out->len & pbMask;
        if (!rc_bit(rc, &d->isMatch[(state << 4) + posState])) {
            unsigned prev = out->len ? out->p[out->len - 1] : 0;
            Prob *probs = d->lit + (size_t)0x300 * ((((unsigned)out->len & lpMask) << d->lc) + (prev >> (8 - d->lc)));
            unsigned sym = 1;
            if (state >= 7) {
                unsigned matchByte = (rep0 < out->len) ? out->p[out->len - rep0 - 1] : 0, offs = 0x100;
                do {
                    matchByte <<= 1;
                    unsigned bit = matchByte & offs;
                    unsigned b = rc_bit(rc, probs + offs + bit + sym);
                    sym = (sym << 1) | b;
                    if (b) offs &= bit; else offs &= ~bit;
                } while (sym < 0x100);
            } else {
                do sym = (sym << 1) | rc_bit(rc, probs + sym); while (sym < 0x100);
            }
            if (!buf_reserve(out, 1)) { rc_status = 2; break; }
            out->p[out->len++] = (uint8_t)sym;
            state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6);
            continue;
        }
        unsigned len;
        if (!rc_bit(rc, &d->isRep[state])) {
            rep3 = rep2; rep2 = rep1; rep1 = rep0;
            len = len_decode(rc, &d->len, posState);
            state = state < 7 ? 7 : 10;
            unsigned lenState = len < 3 ? len : 3;
            unsigned slot = bittree(rc, d->posSlot[lenState], 6);
            if (slot < 4) rep0 = slot;
            else {
                unsigned nd = (slot >> 1) - 1;
                uint32_t dist = (2u | (slot & 1u)) << nd;
                if (slot < 14) dist += bittree_rev(rc, d->posSpecial + dist - slot - 1, nd);
                else {
                    dist += rc_direct(rc, nd - 4) << 4;
                    dist += bittree_rev(rc, d->align, 4);
                }
                rep0 = dist;
            }
            if (rep0 == 0xFFFFFFFFu) { *endMarker = 1; break; }
        } else {
            if (out->len == 0) { rc_status = 1; break; }
            if (!rc_bit(rc, &d->isRepG0[state])) {
                if (!rc_bit(rc, &d->isRep0Long[(state << 4) + posState])) {
                    if (rep0 >= out->len) { rc_status = 1; break; }
                    if (!buf_reserve(out, 1)) { rc_status = 2; break; }
                    out->p[out->len] = out->p[out->len - rep0 - 1]; out->len++;
                    state = state < 7 ? 9 : 11;
                    continue;
                }
            } else {
                uint32_t dist;
                if (!rc_bit(rc, &d->isRepG1[state])) dist = rep1;
                else {
                    if (!rc_bit(rc, &d->isRepG2[state])) dist = rep2;
                    else { dist = rep3; rep3 = rep2; }
                    rep2 = rep1;
                }
                rep1 = rep0; rep0 = dist;
            }
            len = len_decode(rc, &d->repLen, posState);
            state = state < 7 ? 8 : 11;
        }
        len += 2;
        if (rep0 >= out->len) { rc_status = 1; break; }
        uint64_t room = goal - out->len;
        size_t n = len > room ? (size_t)room : len;     // a match may not run past the declared size
        if (!buf_reserve(out, n)) { rc_status = 2; break; }
        const uint8_t *src = out->p + out->len - rep0 - 1;
        uint8_t *dst = out->p + out->len;
        for (size_t i = 0; i < n; i++) dst[i] = src[i];
        out->len += n;
    }
    d->state = state; d->rep0 = rep0; d->rep1 = rep1; d->rep2 = rep2; d->rep3 = rep3;
    if (rc_status == 0 && rc->bad && out->len < goal && !*endMarker) rc_status = 1;
    return rc_status;
}

static void lzma_free(LzmaDec *d) { free(d->lit); d->lit = NULL; }

// 7z "LZMA" coder: 5 property bytes (props, dict size), raw stream. Output size is known.
static int lzma1_decode(const uint8_t *props, size_t plen, const uint8_t *in, size_t inlen, uint64_t outSize, uint64_t cap, Buf *out) {
    if (plen < 5 || outSize > cap) return outSize > cap ? 2 : 1;
    LzmaDec *d = (LzmaDec *)calloc(1, sizeof(LzmaDec));
    if (!d) return 2;
    int rc_ = 1;
    if (lzma_set_props(d, props[0])) {
        RC rc; rc_init(&rc, in, inlen);
        int end = 0;
        if (!rc.bad) {
            out->max = cap;
            if (outSize && !buf_reserve(out, (size_t)outSize)) rc_ = 2;
            else { out->len = 0; rc_ = lzma_decode(d, &rc, out, outSize, &end); }
        }
        if (rc_ == 0 && out->len != outSize && !end) rc_ = 1;
    }
    lzma_free(d); free(d);
    return rc_;
}

// LZMA2: chunks. dictionary property byte is ignored (the whole output is the dictionary).
static int lzma2_decode(const uint8_t *in, size_t inlen, uint64_t cap, Buf *out, size_t *consumed) {
    LzmaDec *d = (LzmaDec *)calloc(1, sizeof(LzmaDec));
    if (!d) return 2;
    int rc_ = 0, havePropsAndState = 0;
    size_t pos = 0;
    out->max = cap;
    for (;;) {
        if (pos >= inlen) { rc_ = 1; break; }
        unsigned control = in[pos++];
        if (control == 0) break;
        if (control == 1 || control == 2) {
            if (pos + 2 > inlen) { rc_ = 1; break; }
            size_t n = (size_t)((in[pos] << 8) | in[pos + 1]) + 1; pos += 2;
            if (pos + n > inlen) { rc_ = 1; break; }
            if (!buf_reserve(out, n)) { rc_ = 2; break; }
            memcpy(out->p + out->len, in + pos, n); out->len += n; pos += n;
            continue;
        }
        if (control < 0x80) { rc_ = 1; break; }
        if (pos + 4 > inlen) { rc_ = 1; break; }
        uint64_t usize = ((uint64_t)(control & 0x1F) << 16) + ((uint64_t)in[pos] << 8) + in[pos + 1] + 1;
        size_t csize = (size_t)((in[pos + 2] << 8) | in[pos + 3]) + 1;
        pos += 4;
        unsigned mode = (control >> 5) & 3;
        if (mode >= 2) {
            if (pos >= inlen || !lzma_set_props(d, in[pos++])) { rc_ = 1; break; }
            havePropsAndState = 1;
        } else if (!havePropsAndState) { rc_ = 1; break; }
        else if (mode == 1) lzma_reset_state(d);
        if (pos + csize > inlen) { rc_ = 1; break; }
        RC rc; rc_init(&rc, in + pos, csize);
        if (rc.bad) { rc_ = 1; break; }
        int end = 0;
        size_t before = out->len;
        rc_ = lzma_decode(d, &rc, out, usize, &end);
        if (rc_ == 0 && out->len - before != usize) rc_ = 1;
        if (rc_) break;
        pos += csize;
    }
    if (consumed) *consumed = pos;
    lzma_free(d); free(d);
    return rc_;
}

// ---------------------------------------------------------------- deflate / gzip / bzip2 helpers

// windowBits: -15 raw deflate, 15+32 zlib or gzip (auto). expect = known output size (0 when unknown).
static int inflate_to(const uint8_t *in, size_t inlen, int windowBits, uint64_t expect, uint64_t cap, Buf *out) {
    z_stream zs; memset(&zs, 0, sizeof zs);
    if (inflateInit2(&zs, windowBits) != Z_OK) return 2;
    out->max = cap;
    if (expect && expect <= cap && !buf_reserve(out, (size_t)expect)) { inflateEnd(&zs); return 2; }
    uint8_t tmp[65536];
    size_t pos = 0;
    int rc = Z_OK, result = 0;
    do {
        if (zs.avail_in == 0) {
            size_t chunk = inlen - pos > 0x40000000u ? 0x40000000u : inlen - pos;
            zs.next_in = (Bytef *)(in + pos); zs.avail_in = (uInt)chunk; pos += chunk;
        }
        zs.next_out = tmp; zs.avail_out = sizeof tmp;
        rc = inflate(&zs, Z_NO_FLUSH);
        size_t got = sizeof tmp - zs.avail_out;
        if (got) { if (!buf_reserve(out, got)) { result = out->failed && out->len + got > cap ? 3 : 2; break; } memcpy(out->p + out->len, tmp, got); out->len += got; }
        if (rc == Z_BUF_ERROR && zs.avail_in == 0 && pos >= inlen) { result = 1; break; }
        if (rc != Z_OK && rc != Z_STREAM_END && rc != Z_BUF_ERROR) { result = 1; break; }
    } while (rc != Z_STREAM_END);
    inflateEnd(&zs);
    return result;   // 0 ok, 1 corrupt, 2 memory, 3 over the cap
}

static int bunzip_to(const uint8_t *in, size_t inlen, uint64_t cap, Buf *out) {
    bz_stream s; memset(&s, 0, sizeof s);
    if (BZ2_bzDecompressInit(&s, 0, 0) != BZ_OK) return 2;
    out->max = cap;
    uint8_t tmp[65536];
    size_t pos = 0;
    int result = 0, rc;
    do {
        if (s.avail_in == 0 && pos < inlen) {
            size_t chunk = inlen - pos > 0x40000000u ? 0x40000000u : inlen - pos;
            s.next_in = (char *)(in + pos); s.avail_in = (unsigned)chunk; pos += chunk;
        }
        s.next_out = (char *)tmp; s.avail_out = sizeof tmp;
        rc = BZ2_bzDecompress(&s);
        size_t got = sizeof tmp - s.avail_out;
        if (got) { if (!buf_reserve(out, got)) { result = out->len + got > cap ? 3 : 2; break; } memcpy(out->p + out->len, tmp, got); out->len += got; }
        if (rc != BZ_OK && rc != BZ_STREAM_END) { result = 1; break; }
        if (rc == BZ_OK && s.avail_in == 0 && pos >= inlen && got == 0) { result = 1; break; }
    } while (rc != BZ_STREAM_END);
    BZ2_bzDecompressEnd(&s);
    return result;
}

// ---------------------------------------------------------------- xz container (LZMA2 blocks)

static int xz_decode(const uint8_t *in, size_t n, uint64_t cap, Buf *out) {
    static const uint8_t magic[6] = { 0xFD, '7', 'z', 'X', 'Z', 0 };
    if (n < 32 || memcmp(in, magic, 6) != 0) return 1;
    unsigned check = in[7] & 0x0F;
    size_t checkSize = check == 0 ? 0 : (check <= 3 ? 4 : (check <= 6 ? 8 : (check <= 9 ? 16 : (check <= 12 ? 32 : 64))));
    size_t pos = 12;
    out->max = cap;
    while (pos < n) {
        if (in[pos] == 0) break;   // index indicator: no more blocks
        size_t hsize = ((size_t)in[pos] + 1) * 4;
        if (pos + hsize > n || hsize < 8) return 1;
        const uint8_t *h = in + pos;
        unsigned flags = h[1];
        size_t hp = 2;
        if (flags & 0x40) { while (hp < hsize && (h[hp] & 0x80)) hp++; hp++; }   // compressed size (skip varint)
        if (flags & 0x80) { while (hp < hsize && (h[hp] & 0x80)) hp++; hp++; }   // uncompressed size
        unsigned nfilters = (flags & 3) + 1;
        int isLzma2 = 0;
        for (unsigned f = 0; f < nfilters; f++) {
            uint64_t fid = 0; unsigned sh = 0;
            while (hp < hsize) { uint8_t c = h[hp++]; fid |= (uint64_t)(c & 0x7F) << sh; sh += 7; if (!(c & 0x80)) break; }
            uint64_t psz = 0; sh = 0;
            while (hp < hsize) { uint8_t c = h[hp++]; psz |= (uint64_t)(c & 0x7F) << sh; sh += 7; if (!(c & 0x80)) break; }
            hp += (size_t)psz;
            if (hp > hsize) return 1;
            if (fid == 0x21) isLzma2 = 1; else return 4;   // other filters (BCJ, delta) are not supported
        }
        if (!isLzma2) return 1;
        size_t used = 0;
        int rc = lzma2_decode(in + pos + hsize, n - pos - hsize, cap, out, &used);
        if (rc) return rc == 2 && out->failed && out->len >= cap ? 3 : rc;
        pos += hsize + used;
        pos = (pos + 3) & ~(size_t)3;
        pos += checkSize;
    }
    return 0;
}

// ---------------------------------------------------------------- the archive object

typedef struct {
    char *name;
    uint64_t size;
    uint64_t a, b, c;     // format specific (offsets, sizes)
    uint32_t d, e;        // format specific (method, folder index ...)
    uint8_t dir, enc;
} Entry;

struct AC_Archive {
    const uint8_t *data; size_t len;     // the archive as given
    uint8_t *own;                        // a decompressed copy it reads from (tar.gz ...), or NULL
    const char *kind;
    int type;                            // 1 zip, 2 7z, 3 tar, 4 single file, 5 ar
    Entry *e; size_t n, cap;
    // 7z
    struct SevenZ *sz;
};

enum { T_ZIP = 1, T_7Z, T_TAR, T_SINGLE, T_AR };

static Entry *add_entry(AC_Archive *a) {
    if (a->n >= AC_MAX_ENTRIES) return NULL;
    if (a->n == a->cap) {
        size_t nc = a->cap ? a->cap * 2 : 64;
        Entry *ne = (Entry *)realloc(a->e, nc * sizeof(Entry));
        if (!ne) return NULL;
        a->e = ne; a->cap = nc;
    }
    Entry *x = &a->e[a->n++];
    memset(x, 0, sizeof *x);
    return x;
}

static char *dup_n(const uint8_t *s, size_t n) {
    char *r = (char *)malloc(n + 1);
    if (!r) return NULL;
    memcpy(r, s, n); r[n] = 0;
    return r;
}

static int valid_utf8(const uint8_t *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        uint8_t c = s[i];
        size_t k;
        if (c < 0x80) k = 0;
        else if (c >= 0xC2 && c < 0xE0) k = 1;
        else if (c >= 0xE0 && c < 0xF0) k = 2;
        else if (c >= 0xF0 && c < 0xF5) k = 3;
        else return 0;
        if (i + k >= n + (k == 0 ? 1 : 0) && k > 0) return 0;
        for (size_t j = 1; j <= k; j++) if (i + j >= n || (s[i + j] & 0xC0) != 0x80) return 0;
        i += k + 1;
    }
    return 1;
}

// A file name from a legacy archive: UTF-8 when it is, else the bytes taken as Latin-1.
static char *name_utf8(const uint8_t *s, size_t n, int flagUtf8) {
    if (flagUtf8 || valid_utf8(s, n)) return dup_n(s, n);
    char *r = (char *)malloc(n * 2 + 1);
    if (!r) return NULL;
    size_t o = 0;
    for (size_t i = 0; i < n; i++) {
        if (s[i] < 0x80) r[o++] = (char)s[i];
        else { r[o++] = (char)(0xC0 | (s[i] >> 6)); r[o++] = (char)(0x80 | (s[i] & 0x3F)); }
    }
    r[o] = 0;
    return r;
}

// ---------------------------------------------------------------- ZIP

static int zip_open(AC_Archive *a, char *err, size_t errlen) {
    const uint8_t *b = a->data; size_t n = a->len;
    if (n < 22) { seterr(err, errlen, "not a ZIP file"); return 0; }
    size_t minPos = n > 65557 ? n - 65557 : 0, pos = (size_t)-1;
    for (size_t i = n - 22 + 1; i-- > minPos;) { if (rd32(b + i) == 0x06054B50u) { pos = i; break; } }
    if (pos == (size_t)-1) { seterr(err, errlen, "the ZIP central directory is missing (damaged or cut file)"); return 0; }
    uint64_t total = rd16(b + pos + 10), cdSize = rd32(b + pos + 12), cdOff = rd32(b + pos + 16);
    if ((total == 0xFFFF || cdSize == 0xFFFFFFFFu || cdOff == 0xFFFFFFFFu) && pos >= 20 && rd32(b + pos - 20) == 0x07064B50u) {
        uint64_t off64 = rd64(b + pos - 20 + 8);
        if (off64 + 56 <= n && rd32(b + off64) == 0x06064B50u) {
            total = rd64(b + off64 + 32); cdSize = rd64(b + off64 + 40); cdOff = rd64(b + off64 + 48);
        }
    }
    if (cdOff > n || cdSize > n - cdOff) { seterr(err, errlen, "the ZIP directory points outside the file"); return 0; }
    size_t p = (size_t)cdOff, end = (size_t)(cdOff + cdSize);
    for (uint64_t k = 0; k < total && k < AC_MAX_ENTRIES; k++) {
        if (end - p < 46 || rd32(b + p) != 0x02014B50u) break;
        unsigned flags = rd16(b + p + 8), method = rd16(b + p + 10);
        uint64_t csize = rd32(b + p + 20), usize = rd32(b + p + 24), lho = rd32(b + p + 42);
        size_t nl = rd16(b + p + 28), el = rd16(b + p + 30), cl = rd16(b + p + 32);
        if (end - p < 46 + nl + el + cl) break;
        const uint8_t *extra = b + p + 46 + nl;
        for (size_t q = 0; q + 4 <= el;) {
            unsigned xid = rd16(extra + q), sz = rd16(extra + q + 2);
            if (q + 4 + sz > el) break;
            if (xid == 1) {
                size_t o = q + 4;
                if (usize == 0xFFFFFFFFu && o + 8 <= q + 4 + sz) { usize = rd64(extra + o); o += 8; }
                if (csize == 0xFFFFFFFFu && o + 8 <= q + 4 + sz) { csize = rd64(extra + o); o += 8; }
                if (lho == 0xFFFFFFFFu && o + 8 <= q + 4 + sz) { lho = rd64(extra + o); o += 8; }
            }
            q += 4 + sz;
        }
        Entry *x = add_entry(a);
        if (!x) break;
        x->name = name_utf8(b + p + 46, nl, (flags & 0x800) != 0);
        if (!x->name) { a->n--; break; }
        x->size = usize; x->a = lho; x->b = csize; x->d = method; x->e = flags;
        size_t ln = strlen(x->name);
        x->dir = ln > 0 && x->name[ln - 1] == '/';
        x->enc = (flags & 1) || method == 99;
        p += 46 + nl + el + cl;
    }
    if (a->n == 0) { seterr(err, errlen, "the ZIP file has no entries"); return 0; }
    a->kind = "zip";
    return 1;
}

static int zip_read(AC_Archive *a, Entry *x, uint64_t cap, Buf *out) {
    const uint8_t *b = a->data; size_t n = a->len;
    uint64_t lho = x->a;
    if (lho + 30 > n || rd32(b + lho) != 0x04034B50u) return 1;
    uint64_t start = lho + 30 + rd16(b + lho + 26) + rd16(b + lho + 28);
    if (start > n || x->b > n - start) return 1;
    const uint8_t *src = b + start; size_t clen = (size_t)x->b;
    if (x->size > cap) return 3;
    switch (x->d) {
        case 0:
            out->max = cap;
            if (!buf_reserve(out, clen)) return 2;
            if (clen) memcpy(out->p, src, clen); out->len = clen; return 0;
        case 8: return inflate_to(src, clen, -15, x->size, cap, out);
        case 12: return bunzip_to(src, clen, cap, out);
        case 14: {   // LZMA: version(2) propsSize(2) props, then the stream
            if (clen < 9) return 1;
            unsigned psz = rd16(src + 2);
            if (psz < 5 || 4 + psz > clen) return 1;
            return lzma1_decode(src + 4, psz, src + 4 + psz, clen - 4 - psz, x->size, cap, out);
        }
        default: return 4;
    }
}

// ---------------------------------------------------------------- TAR

static uint64_t tar_num(const uint8_t *f, size_t n) {
    if (f[0] & 0x80) { uint64_t v = f[0] & 0x7F; for (size_t i = 1; i < n; i++) v = (v << 8) | f[i]; return v; }
    uint64_t v = 0;
    size_t i = 0;
    while (i < n && (f[i] == ' ' || f[i] == 0)) i++;
    for (; i < n && f[i] >= '0' && f[i] <= '7'; i++) v = (v << 3) | (uint64_t)(f[i] - '0');
    return v;
}

static int tar_header_ok(const uint8_t *h) {
    uint64_t stored = tar_num(h + 148, 8), sum = 0, sumSigned = 0;
    for (int i = 0; i < 512; i++) {
        uint8_t c = (i >= 148 && i < 156) ? ' ' : h[i];
        sum += c; sumSigned += (int8_t)c;
    }
    return stored == sum || stored == (uint64_t)sumSigned;
}

static int looks_like_tar(const uint8_t *b, size_t n) {
    if (n < 512) return 0;
    if (memcmp(b + 257, "ustar", 5) == 0) return 1;
    int zero = 1;
    for (int i = 0; i < 512; i++) if (b[i]) { zero = 0; break; }
    return !zero && tar_header_ok(b) && b[0] != 0;
}

static int tar_open(AC_Archive *a, const uint8_t *b, size_t n) {
    size_t pos = 0;
    char *longName = NULL;
    while (pos + 512 <= n) {
        const uint8_t *h = b + pos;
        int zero = 1;
        for (int i = 0; i < 512; i++) if (h[i]) { zero = 0; break; }
        if (zero) break;
        if (!tar_header_ok(h)) break;
        uint64_t size = tar_num(h + 124, 12);
        char type = (char)h[156];
        pos += 512;
        if (size > n - pos) size = n - pos;
        if (type == 'L') {   // GNU long name
            free(longName);
            size_t l = (size_t)size; while (l > 0 && b[pos + l - 1] == 0) l--;
            longName = dup_n(b + pos, l);
        } else if (type == 'x' || type == 'g') {   // pax: "<len> key=value\n"
            if (type == 'x') {
                size_t q = 0;
                while (q < size) {
                    size_t len = 0, s = q;
                    while (q < size && b[pos + q] >= '0' && b[pos + q] <= '9') { len = len * 10 + (size_t)(b[pos + q] - '0'); q++; }
                    if (len == 0 || s + len > size) break;
                    size_t kv = q + 1;   // after the space
                    if (kv + 5 < s + len && memcmp(b + pos + kv, "path=", 5) == 0) {
                        free(longName);
                        longName = dup_n(b + pos + kv + 5, s + len - kv - 5 - 1);
                    }
                    q = s + len;
                }
            }
        } else {
            char nm[101]; memcpy(nm, h, 100); nm[100] = 0;
            char *full = NULL;
            if (longName) { full = longName; longName = NULL; }
            else {
                size_t nl = strlen(nm);
                if (memcmp(h + 257, "ustar", 5) == 0 && h[345]) {
                    char pre[156]; memcpy(pre, h + 345, 155); pre[155] = 0;
                    size_t pl = strlen(pre);
                    full = (char *)malloc(pl + 1 + nl + 1);
                    if (full) { memcpy(full, pre, pl); full[pl] = '/'; memcpy(full + pl + 1, nm, nl + 1); }
                } else full = dup_n((const uint8_t *)nm, nl);
            }
            if (!full) break;
            Entry *x = add_entry(a);
            if (!x) { free(full); break; }
            x->name = full; x->size = (type == '5') ? 0 : size; x->a = pos;
            size_t fl = strlen(full);
            x->dir = type == '5' || (fl > 0 && full[fl - 1] == '/');
            if (type == '1' || type == '2' || type == '3' || type == '4' || type == '6') x->size = 0;
            x->d = (type == '0' || type == 0 || type == '7') ? 1 : 0;   // d = 1 when it has data
        }
        pos += (size_t)((size + 511) / 512) * 512;
    }
    free(longName);
    return a->n > 0;
}

// ---------------------------------------------------------------- ar (.deb)

static int ar_open(AC_Archive *a) {
    const uint8_t *b = a->data; size_t n = a->len, pos = 8;
    char *table = NULL; size_t tableLen = 0;
    while (pos + 60 <= n) {
        const uint8_t *h = b + pos;
        if (h[58] != '`' || h[59] != '\n') break;
        char sz[11]; memcpy(sz, h + 48, 10); sz[10] = 0;
        uint64_t size = strtoull(sz, NULL, 10);
        pos += 60;
        if (size > n - pos) size = n - pos;
        char nm[17]; memcpy(nm, h, 16); nm[16] = 0;
        size_t l = 16; while (l > 0 && nm[l - 1] == ' ') l--; nm[l] = 0;
        size_t dataOff = pos, dataSize = (size_t)size;
        char *name = NULL;
        if (strcmp(nm, "//") == 0) { free(table); table = dup_n(b + pos, (size_t)size); tableLen = (size_t)size; }
        else if (strcmp(nm, "/") == 0 || strcmp(nm, "/SYM64/") == 0) { /* symbol table */ }
        else if (nm[0] == '/' && nm[1] >= '0' && nm[1] <= '9' && table) {
            size_t off = (size_t)strtoul(nm + 1, NULL, 10);
            if (off < tableLen) { size_t e = off; while (e < tableLen && table[e] != '/' && table[e] != '\n') e++; name = dup_n((const uint8_t *)table + off, e - off); }
        } else if (strncmp(nm, "#1/", 3) == 0) {
            size_t nlen = (size_t)strtoul(nm + 3, NULL, 10);
            if (nlen <= dataSize) { name = dup_n(b + dataOff, nlen); dataOff += nlen; dataSize -= nlen; }
        } else {
            size_t nlen = strlen(nm); if (nlen && nm[nlen - 1] == '/') nm[--nlen] = 0;
            name = dup_n((const uint8_t *)nm, nlen);
        }
        if (name) {
            Entry *x = add_entry(a);
            if (!x) { free(name); break; }
            x->name = name; x->size = dataSize; x->a = dataOff;
        }
        pos += (size_t)size + (size & 1);
    }
    free(table);
    return a->n > 0;
}

// ---------------------------------------------------------------- 7z

typedef struct { uint64_t cid; uint32_t nIn, nOut; uint8_t *props; size_t propsLen; } Coder;
typedef struct {
    Coder *coders; uint32_t nCoders;
    uint32_t *bindIn, *bindOut; uint32_t nBind;
    uint32_t *packed; uint32_t nPacked;
    uint64_t *unpack; uint32_t nOutTotal;
    uint32_t firstPack;
    uint32_t nSub;
    int crcDefined;
} Folder;

typedef struct {
    uint64_t packPos; uint64_t *packSizes; uint32_t nPack;
    Folder *folders; uint32_t nFolders;
    uint64_t *subSizes; uint32_t nSubTotal;    // all substreams of all folders, in order
} Streams;

typedef struct { const uint8_t *p; size_t n, pos; int bad; } R7;

static uint8_t r7_byte(R7 *r) { if (r->pos >= r->n) { r->bad = 1; return 0; } return r->p[r->pos++]; }
static void r7_skip(R7 *r, uint64_t k) { if (k > r->n - r->pos) { r->bad = 1; r->pos = r->n; } else r->pos += (size_t)k; }
static uint64_t r7_num(R7 *r) {
    uint8_t first = r7_byte(r), mask = 0x80;
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) {
        if ((first & mask) == 0) { v += (uint64_t)(first & (mask - 1)) << (8 * i); return v; }
        v |= (uint64_t)r7_byte(r) << (8 * i);
        mask >>= 1;
    }
    return v;
}
static uint32_t r7_count(R7 *r, uint32_t limit) {   // a count that sizes an allocation: bounded
    uint64_t v = r7_num(r);
    if (v > limit) { r->bad = 1; return 0; }
    return (uint32_t)v;
}

static void streams_free(Streams *s) {
    for (uint32_t i = 0; i < s->nFolders; i++) {
        Folder *f = &s->folders[i];
        for (uint32_t c = 0; c < f->nCoders; c++) free(f->coders[c].props);
        free(f->coders); free(f->bindIn); free(f->bindOut); free(f->packed); free(f->unpack);
    }
    free(s->folders); free(s->packSizes); free(s->subSizes);
    memset(s, 0, sizeof *s);
}

// A digest table: returns how many digests were defined (they are skipped; we do not verify them).
static void r7_digests(R7 *r, uint32_t n) {
    uint8_t all = r7_byte(r);
    uint32_t defined = n;
    if (!all) {
        defined = 0;
        uint8_t byte = 0, mask = 0;
        for (uint32_t i = 0; i < n; i++) {
            if (mask == 0) { byte = r7_byte(r); mask = 0x80; }
            if (byte & mask) defined++;
            mask >>= 1;
        }
    }
    r7_skip(r, (uint64_t)defined * 4);
}

static uint32_t folder_final_out(const Folder *f) {
    for (uint32_t o = 0; o < f->nOutTotal; o++) {
        int bound = 0;
        for (uint32_t k = 0; k < f->nBind; k++) if (f->bindOut[k] == o) { bound = 1; break; }
        if (!bound) return o;
    }
    return 0;
}

static int parse_folder(R7 *r, Folder *f) {
    f->nCoders = r7_count(r, 32);
    if (r->bad || f->nCoders == 0) return 0;
    f->coders = (Coder *)calloc(f->nCoders, sizeof(Coder));
    if (!f->coders) return 0;
    uint32_t totalIn = 0, totalOut = 0;
    for (uint32_t c = 0; c < f->nCoders; c++) {
        Coder *cd = &f->coders[c];
        uint8_t flag = r7_byte(r);
        unsigned idSize = flag & 0x0F;
        if (idSize > 8 || (flag & 0x80)) return 0;
        uint64_t cidv = 0;
        for (unsigned i = 0; i < idSize; i++) cidv = (cidv << 8) | r7_byte(r);
        cd->cid = cidv; cd->nIn = 1; cd->nOut = 1;
        if (flag & 0x10) { cd->nIn = r7_count(r, 32); cd->nOut = r7_count(r, 32); }
        if (flag & 0x20) {
            uint64_t ps = r7_num(r);
            if (ps > 1024 || ps > r->n - r->pos) return 0;
            cd->props = (uint8_t *)malloc((size_t)ps + 1);
            if (!cd->props) return 0;
            memcpy(cd->props, r->p + r->pos, (size_t)ps);
            cd->propsLen = (size_t)ps;
            r->pos += (size_t)ps;
        }
        totalIn += cd->nIn; totalOut += cd->nOut;
        if (r->bad || totalIn > 64 || totalOut > 64) return 0;
    }
    if (totalOut == 0) return 0;
    f->nOutTotal = totalOut;
    f->nBind = totalOut - 1;
    f->bindIn = (uint32_t *)calloc(f->nBind + 1, sizeof(uint32_t));
    f->bindOut = (uint32_t *)calloc(f->nBind + 1, sizeof(uint32_t));
    if (!f->bindIn || !f->bindOut) return 0;
    for (uint32_t k = 0; k < f->nBind; k++) { f->bindIn[k] = r7_count(r, 64); f->bindOut[k] = r7_count(r, 64); }
    if (totalIn < f->nBind) return 0;
    f->nPacked = totalIn - f->nBind;
    f->packed = (uint32_t *)calloc(f->nPacked + 1, sizeof(uint32_t));
    if (!f->packed) return 0;
    if (f->nPacked == 1) {
        int found = 0;
        for (uint32_t i = 0; i < totalIn; i++) {
            int bound = 0;
            for (uint32_t k = 0; k < f->nBind; k++) if (f->bindIn[k] == i) { bound = 1; break; }
            if (!bound) { f->packed[0] = i; found = 1; break; }
        }
        if (!found) return 0;
    } else for (uint32_t i = 0; i < f->nPacked; i++) f->packed[i] = r7_count(r, 64);
    return !r->bad;
}

static int parse_streams(R7 *r, Streams *st) {
    uint8_t type = r7_byte(r);
    if (type == 0x06) {   // PackInfo
        st->packPos = r7_num(r);
        st->nPack = r7_count(r, 1u << 20);
        st->packSizes = (uint64_t *)calloc(st->nPack + 1, sizeof(uint64_t));
        if (!st->packSizes) return 0;
        for (;;) {
            uint8_t t = r7_byte(r);
            if (r->bad) return 0;
            if (t == 0) break;
            if (t == 0x09) for (uint32_t i = 0; i < st->nPack; i++) st->packSizes[i] = r7_num(r);
            else if (t == 0x0A) r7_digests(r, st->nPack);
            else return 0;
        }
        type = r7_byte(r);
    }
    if (type == 0x07) {   // UnpackInfo
        if (r7_byte(r) != 0x0B) return 0;
        st->nFolders = r7_count(r, 1u << 20);
        if (r7_byte(r) != 0) return 0;   // external
        st->folders = (Folder *)calloc(st->nFolders + 1, sizeof(Folder));
        if (!st->folders) return 0;
        uint32_t pack = 0;
        for (uint32_t i = 0; i < st->nFolders; i++) {
            if (!parse_folder(r, &st->folders[i])) return 0;
            st->folders[i].firstPack = pack;
            pack += st->folders[i].nPacked;
        }
        if (r7_byte(r) != 0x0C) return 0;
        for (uint32_t i = 0; i < st->nFolders; i++) {
            Folder *f = &st->folders[i];
            f->unpack = (uint64_t *)calloc(f->nOutTotal + 1, sizeof(uint64_t));
            if (!f->unpack) return 0;
            for (uint32_t o = 0; o < f->nOutTotal; o++) f->unpack[o] = r7_num(r);
            f->nSub = 1;
        }
        for (;;) {
            uint8_t t = r7_byte(r);
            if (r->bad) return 0;
            if (t == 0) break;
            if (t == 0x0A) {
                uint8_t all = r7_byte(r);
                uint32_t n = st->nFolders;
                uint8_t byte = 0, mask = 0;
                for (uint32_t i = 0; i < n; i++) {
                    int def = all;
                    if (!all) { if (mask == 0) { byte = r7_byte(r); mask = 0x80; } def = (byte & mask) != 0; mask >>= 1; }
                    st->folders[i].crcDefined = def;
                    if (def) r7_skip(r, 4);
                }
            } else return 0;
        }
        type = r7_byte(r);
    }
    int haveSizes = 0;
    if (type == 0x08) {   // SubStreamsInfo
        uint64_t total = 0;
        for (;;) {
            uint8_t t = r7_byte(r);
            if (r->bad) return 0;
            if (t == 0) break;
            if (t == 0x0D) {
                for (uint32_t i = 0; i < st->nFolders; i++) st->folders[i].nSub = r7_count(r, 1u << 22);
            } else if (t == 0x09) {
                total = 0;
                for (uint32_t i = 0; i < st->nFolders; i++) total += st->folders[i].nSub;
                if (total > (1u << 23)) return 0;
                st->subSizes = (uint64_t *)calloc((size_t)total + 1, sizeof(uint64_t));
                if (!st->subSizes) return 0;
                uint32_t k = 0;
                for (uint32_t i = 0; i < st->nFolders; i++) {
                    Folder *f = &st->folders[i];
                    if (f->nSub == 0) continue;
                    uint64_t sum = 0, fsize = f->unpack[folder_final_out(f)];
                    for (uint32_t j = 0; j + 1 < f->nSub; j++) { st->subSizes[k] = r7_num(r); sum += st->subSizes[k]; k++; }
                    if (sum > fsize) return 0;
                    st->subSizes[k++] = fsize - sum;
                }
                st->nSubTotal = k;
                haveSizes = 1;
            } else if (t == 0x0A) {
                uint32_t count = 0;
                for (uint32_t i = 0; i < st->nFolders; i++) {
                    Folder *f = &st->folders[i];
                    if (!(f->nSub == 1 && f->crcDefined)) count += f->nSub;
                }
                r7_digests(r, count);
            } else return 0;
        }
        type = r7_byte(r);
    }
    if (!haveSizes) {   // one substream per folder unless the sizes said otherwise
        uint64_t total = 0;
        for (uint32_t i = 0; i < st->nFolders; i++) total += st->folders[i].nSub;
        if (total > (1u << 23)) return 0;
        st->subSizes = (uint64_t *)calloc((size_t)total + 1, sizeof(uint64_t));
        if (!st->subSizes) return 0;
        uint32_t k = 0;
        for (uint32_t i = 0; i < st->nFolders; i++) {
            Folder *f = &st->folders[i];
            if (f->nSub == 1) st->subSizes[k++] = f->unpack[folder_final_out(f)];
            else if (f->nSub > 1) return 0;
        }
        st->nSubTotal = k;
    }
    return !r->bad && type == 0;
}

#define AC_FOLDER_CAP (160ull * 1024ull * 1024ull)

static int sz_run(const uint8_t *file, size_t flen, const Streams *st, const Folder *f, uint32_t outIdx, uint64_t cap, Buf *res, int depth) {
    if (depth > 8) return 1;
    uint32_t cumIn = 0, cumOut = 0, ci = 0;
    for (; ci < f->nCoders; ci++) {
        if (outIdx < cumOut + f->coders[ci].nOut) break;
        cumIn += f->coders[ci].nIn; cumOut += f->coders[ci].nOut;
    }
    if (ci >= f->nCoders) return 1;
    const Coder *c = &f->coders[ci];
    if (c->nIn != 1 || c->nOut != 1) return 4;
    if (c->cid == 0x06F10701ull) return 5;   // AES
    const uint8_t *in = NULL; size_t inlen = 0;
    Buf tmp; memset(&tmp, 0, sizeof tmp); tmp.max = cap;
    int bound = 0;
    for (uint32_t k = 0; k < f->nBind; k++) {
        if (f->bindIn[k] == cumIn) {
            int rc = sz_run(file, flen, st, f, f->bindOut[k], cap, &tmp, depth + 1);
            if (rc) { free(tmp.p); return rc; }
            in = tmp.p; inlen = tmp.len; bound = 1;
            break;
        }
    }
    if (!bound) {
        int found = -1;
        for (uint32_t j = 0; j < f->nPacked; j++) if (f->packed[j] == cumIn) { found = (int)j; break; }
        if (found < 0) return 1;
        uint32_t pi = f->firstPack + (uint32_t)found;
        if (pi >= st->nPack) return 1;
        uint64_t off = 32 + st->packPos;
        for (uint32_t q = 0; q < pi; q++) { if (off + st->packSizes[q] < off) return 1; off += st->packSizes[q]; }
        uint64_t sz = st->packSizes[pi];
        if (off > flen || sz > flen - off) return 1;
        in = file + off; inlen = (size_t)sz;
    }
    uint64_t outSize = f->unpack[outIdx];
    int rc = 4;
    if (outSize > cap) rc = 3;
    else switch (c->cid) {
        case 0x00:
            res->max = cap;
            if (inlen < outSize) rc = 1;
            else if (!buf_reserve(res, (size_t)outSize)) rc = 2;
            else { if (outSize) memcpy(res->p, in, (size_t)outSize); res->len = (size_t)outSize; rc = 0; }
            break;
        case 0x030101: rc = lzma1_decode(c->props, c->propsLen, in, inlen, outSize, cap, res); break;
        case 0x21: rc = lzma2_decode(in, inlen, cap, res, NULL); if (rc == 0 && res->len != outSize) rc = 1; break;
        case 0x040108: rc = inflate_to(in, inlen, -15, outSize, cap, res); break;
        case 0x040202: rc = bunzip_to(in, inlen, cap, res); break;
        default: rc = 4;
    }
    free(tmp.p);
    return rc;
}

static int sz_decode_folder(const uint8_t *file, size_t flen, const Streams *st, uint32_t fi, uint64_t cap, Buf *out) {
    if (fi >= st->nFolders) return 1;
    const Folder *f = &st->folders[fi];
    return sz_run(file, flen, st, f, folder_final_out(f), cap, out, 0);
}

struct SevenZ {
    Streams st;
    uint8_t *cache; size_t cacheLen; uint32_t cacheFolder;
    uint8_t *header;   // the decoded header, when it was packed
};

static void utf16_to_utf8(const uint8_t *p, size_t units, char *out) {
    size_t o = 0;
    for (size_t i = 0; i < units; i++) {
        uint32_t c = rd16(p + 2 * i);
        if (c >= 0xD800 && c < 0xDC00 && i + 1 < units) {
            uint32_t d = rd16(p + 2 * (i + 1));
            if (d >= 0xDC00 && d < 0xE000) { c = 0x10000 + ((c - 0xD800) << 10) + (d - 0xDC00); i++; }
        }
        if (c < 0x80) out[o++] = (char)c;
        else if (c < 0x800) { out[o++] = (char)(0xC0 | (c >> 6)); out[o++] = (char)(0x80 | (c & 0x3F)); }
        else if (c < 0x10000) { out[o++] = (char)(0xE0 | (c >> 12)); out[o++] = (char)(0x80 | ((c >> 6) & 0x3F)); out[o++] = (char)(0x80 | (c & 0x3F)); }
        else { out[o++] = (char)(0xF0 | (c >> 18)); out[o++] = (char)(0x80 | ((c >> 12) & 0x3F)); out[o++] = (char)(0x80 | ((c >> 6) & 0x3F)); out[o++] = (char)(0x80 | (c & 0x3F)); }
    }
    out[o] = 0;
}

static int sz_parse_files(AC_Archive *a, R7 *r, struct SevenZ *z) {
    uint32_t nFiles = r7_count(r, AC_MAX_ENTRIES);
    uint8_t *emptyStream = (uint8_t *)calloc(nFiles + 1, 1), *emptyFile = (uint8_t *)calloc(nFiles + 1, 1);
    char **names = (char **)calloc(nFiles + 1, sizeof(char *));
    if (!emptyStream || !emptyFile || !names) { free(emptyStream); free(emptyFile); free(names); return 0; }
    uint32_t nEmpty = 0;
    int ok = 1;
    while (!r->bad) {
        uint64_t type = r7_num(r);
        if (type == 0) break;
        uint64_t size = r7_num(r);
        if (size > r->n - r->pos) { ok = 0; break; }
        size_t end = r->pos + (size_t)size;
        if (type == 0x0E) {
            uint8_t byte = 0, mask = 0;
            for (uint32_t i = 0; i < nFiles; i++) {
                if (mask == 0) { byte = r7_byte(r); mask = 0x80; }
                emptyStream[i] = (byte & mask) != 0; mask >>= 1;
                if (emptyStream[i]) nEmpty++;
            }
        } else if (type == 0x0F) {
            uint8_t byte = 0, mask = 0;
            for (uint32_t i = 0; i < nEmpty; i++) {
                if (mask == 0) { byte = r7_byte(r); mask = 0x80; }
                uint32_t seen = 0, idx = 0;
                for (idx = 0; idx < nFiles; idx++) if (emptyStream[idx]) { if (seen == i) break; seen++; }
                if (idx < nFiles) emptyFile[idx] = (byte & mask) != 0;
                mask >>= 1;
            }
        } else if (type == 0x11) {
            if (r7_byte(r) != 0) { ok = 0; break; }   // external names
            size_t p = r->pos;
            for (uint32_t i = 0; i < nFiles; i++) {
                size_t start = p;
                while (p + 2 <= end && rd16(r->p + p) != 0) p += 2;
                if (p + 2 > end) { ok = 0; break; }
                size_t units = (p - start) / 2;
                names[i] = (char *)malloc(units * 4 + 1);
                if (!names[i]) { ok = 0; break; }
                utf16_to_utf8(r->p + start, units, names[i]);
                for (char *q = names[i]; *q; q++) if (*q == '\\') *q = '/';
                p += 2;
            }
            if (!ok) break;
        }
        r->pos = end;
    }
    if (r->bad) ok = 0;
    if (ok) {
        uint32_t fi = 0, sub = 0, subTotal = 0;     // folder index, substream within the folder, global substream
        uint64_t offset = 0;
        for (uint32_t i = 0; i < nFiles && ok; i++) {
            Entry *x = add_entry(a);
            if (!x) { ok = 0; break; }
            x->name = names[i]; names[i] = NULL;
            if (!x->name) x->name = dup_n((const uint8_t *)"?", 1);
            x->d = 0xFFFFFFFFu;
            if (emptyStream[i]) { x->dir = !emptyFile[i]; x->size = 0; continue; }
            while (fi < z->st.nFolders && sub >= z->st.folders[fi].nSub) { fi++; sub = 0; offset = 0; }
            if (fi >= z->st.nFolders || subTotal >= z->st.nSubTotal) { ok = 0; break; }
            x->d = fi; x->a = offset; x->size = z->st.subSizes[subTotal];
            for (uint32_t c = 0; c < z->st.folders[fi].nCoders; c++) if (z->st.folders[fi].coders[c].cid == 0x06F10701ull) x->enc = 1;
            offset += x->size; sub++; subTotal++;
        }
    }
    for (uint32_t i = 0; i < nFiles; i++) free(names[i]);
    free(names); free(emptyStream); free(emptyFile);
    return ok;
}

static int sz_open(AC_Archive *a, char *err, size_t errlen) {
    const uint8_t *b = a->data; size_t n = a->len;
    if (n < 32) { seterr(err, errlen, "the 7z file is cut short"); return 0; }
    uint64_t off = rd64(b + 12), size = rd64(b + 20);
    if (size == 0) { seterr(err, errlen, "the 7z archive is empty"); return 0; }
    if (off > n - 32 || size > n - 32 - off) { seterr(err, errlen, "the 7z header points outside the file (cut or damaged file)"); return 0; }
    struct SevenZ *z = (struct SevenZ *)calloc(1, sizeof *z);
    if (!z) return 0;
    z->cacheFolder = 0xFFFFFFFFu;
    a->sz = z;
    const uint8_t *hp = b + 32 + off; size_t hn = (size_t)size;
    uint8_t *owned = NULL;
    for (int round = 0; round < 4; round++) {
        if (hn == 0) { seterr(err, errlen, "empty 7z header"); free(owned); return 0; }
        if (hp[0] == 0x17) {   // the header is itself packed
            R7 r = { hp, hn, 1, 0 };
            Streams st; memset(&st, 0, sizeof st);
            if (!parse_streams(&r, &st) || st.nFolders == 0) { streams_free(&st); free(owned); seterr(err, errlen, "unreadable 7z header"); return 0; }
            Buf out; memset(&out, 0, sizeof out);
            int rc = sz_decode_folder(b, n, &st, 0, 64ull * 1024 * 1024, &out);
            streams_free(&st);
            if (rc) { free(out.p); free(owned); seterr(err, errlen, rc == 5 ? "the 7z header is encrypted (password needed)" : rc == 4 ? "the 7z header uses an unsupported method" : "the 7z header could not be unpacked"); return 0; }
            free(owned); owned = out.p; hp = out.p; hn = out.len;
            continue;
        }
        if (hp[0] != 0x01) { free(owned); seterr(err, errlen, "unknown 7z header"); return 0; }
        R7 r = { hp, hn, 1, 0 };
        int hasFiles = 0, ok = 1;
        for (;;) {
            uint8_t t = r7_byte(&r);
            if (r.bad) { ok = 0; break; }
            if (t == 0) break;
            if (t == 0x02) {   // ArchiveProperties
                for (;;) { uint8_t pt = r7_byte(&r); if (r.bad || pt == 0) break; r7_skip(&r, r7_num(&r)); }
            } else if (t == 0x03) { r7_skip(&r, 0); ok = 0; break; }   // additional streams: not used by real archives
            else if (t == 0x04) { if (!parse_streams(&r, &z->st)) { ok = 0; break; } }
            else if (t == 0x05) { if (!sz_parse_files(a, &r, z)) { ok = 0; break; } hasFiles = 1; }
            else { ok = 0; break; }
        }
        if (!ok || !hasFiles || a->n == 0) {
            free(owned);
            seterr(err, errlen, a->n == 0 && ok ? "the 7z archive has no files" : "the 7z header could not be read");
            return 0;
        }
        z->header = owned;
        a->kind = "7z";
        return 1;
    }
    free(owned);
    seterr(err, errlen, "the 7z header is nested too deeply");
    return 0;
}

static int sz_read(AC_Archive *a, Entry *x, uint64_t cap, Buf *out) {
    struct SevenZ *z = a->sz;
    if (x->d == 0xFFFFFFFFu) { out->max = cap; return 0; }   // empty file
    if (x->size > cap) return 3;
    if (z->cacheFolder != x->d) {
        free(z->cache); z->cache = NULL; z->cacheLen = 0; z->cacheFolder = 0xFFFFFFFFu;
        Buf b; memset(&b, 0, sizeof b);
        int rc = sz_decode_folder(a->data, a->len, &z->st, x->d, AC_FOLDER_CAP, &b);
        if (rc) { free(b.p); return rc == 3 ? 6 : rc; }   // 6: the solid block itself is too big
        z->cache = b.p; z->cacheLen = b.len; z->cacheFolder = x->d;
    }
    if (x->a > z->cacheLen || x->size > z->cacheLen - x->a) return 1;
    out->max = cap;
    if (!buf_reserve(out, (size_t)x->size)) return 2;
    if (x->size) memcpy(out->p, z->cache + x->a, (size_t)x->size);
    out->len = (size_t)x->size;
    return 0;
}

// ---------------------------------------------------------------- open / read / close

static const char *base_noext(const char *hint, char *buf, size_t n) {
    const char *slash = hint ? strrchr(hint, '/') : NULL;
    const char *name = hint ? (slash ? slash + 1 : hint) : "data";
    strncpy(buf, name && *name ? name : "data", n - 1); buf[n - 1] = 0;
    char *dot = strrchr(buf, '.');
    if (dot && dot != buf) *dot = 0;
    return buf;
}

static int single_open(AC_Archive *a, uint8_t *own, size_t len, const char *hint, const char *kind, const char *tarKind) {
    a->own = own;
    if (looks_like_tar(own, len)) {
        a->data = own; a->len = len;
        if (tar_open(a, own, len)) { a->type = T_TAR; a->kind = tarKind; return 1; }
    }
    a->data = own; a->len = len;
    Entry *x = add_entry(a);
    if (!x) return 0;
    char nm[256];
    base_noext(hint, nm, sizeof nm);
    x->name = dup_n((const uint8_t *)nm, strlen(nm));
    x->size = len;
    a->type = T_SINGLE; a->kind = kind;
    return x->name != NULL;
}

void ac_close(AC_Archive *a) {
    if (!a) return;
    for (size_t i = 0; i < a->n; i++) free(a->e[i].name);
    free(a->e);
    free(a->own);
    if (a->sz) { streams_free(&a->sz->st); free(a->sz->cache); free(a->sz->header); free(a->sz); }
    free(a);
}

AC_Archive *ac_open(const uint8_t *data, size_t len, const char *hint, char *err, size_t errlen) {
    if (!data || len < 6) { seterr(err, errlen, "the file is too short to be an archive"); return NULL; }
    AC_Archive *a = (AC_Archive *)calloc(1, sizeof *a);
    if (!a) { seterr(err, errlen, "out of memory"); return NULL; }
    a->data = data; a->len = len;
    int ok = 0;
    Buf out; memset(&out, 0, sizeof out);
    if (data[0] == 'P' && data[1] == 'K' && (data[2] == 3 || data[2] == 5 || data[2] == 7)) {
        a->type = T_ZIP; ok = zip_open(a, err, errlen);
    } else if (len >= 32 && memcmp(data, "7z\xBC\xAF\x27\x1C", 6) == 0) {
        a->type = T_7Z; ok = sz_open(a, err, errlen);
    } else if (memcmp(data, "Rar!\x1A\x07", 6) == 0) {
        seterr(err, errlen, "RAR archives cannot be opened (the RAR format has no free decoder); ask for ZIP, 7z or TAR.GZ instead");
    } else if (data[0] == 0x1F && data[1] == 0x8B) {
        int rc = inflate_to(data, len, 15 + 32, 0, AC_STREAM_CAP, &out);
        if (rc) { seterr(err, errlen, rc == 3 ? "the gzip file expands to more than 192 MB" : "the gzip data is damaged"); free(out.p); }
        else ok = single_open(a, out.p ? out.p : (uint8_t *)calloc(1, 1), out.len, hint, "gz", "tar.gz");
    } else if (memcmp(data, "BZh", 3) == 0) {
        int rc = bunzip_to(data, len, AC_STREAM_CAP, &out);
        if (rc) { seterr(err, errlen, rc == 3 ? "the bzip2 file expands to more than 192 MB" : "the bzip2 data is damaged"); free(out.p); }
        else ok = single_open(a, out.p ? out.p : (uint8_t *)calloc(1, 1), out.len, hint, "bz2", "tar.bz2");
    } else if (len >= 32 && memcmp(data, "\xFD" "7zXZ\0", 6) == 0) {
        int rc = xz_decode(data, len, AC_STREAM_CAP, &out);
        if (rc) { seterr(err, errlen, rc == 3 ? "the xz file expands to more than 192 MB" : rc == 4 ? "this xz file uses a filter that is not supported" : "the xz data is damaged"); free(out.p); }
        else ok = single_open(a, out.p ? out.p : (uint8_t *)calloc(1, 1), out.len, hint, "xz", "tar.xz");
    } else if (len >= 68 && memcmp(data, "!<arch>\n", 8) == 0) {
        a->type = T_AR;
        ok = ar_open(a);
        if (ok) a->kind = "ar"; else seterr(err, errlen, "the ar archive has no members");
    } else if (looks_like_tar(data, len)) {
        a->type = T_TAR;
        ok = tar_open(a, data, len);
        if (ok) a->kind = "tar"; else seterr(err, errlen, "the tar archive has no entries");
    } else {
        seterr(err, errlen, "this is not a supported archive");
    }
    if (!ok) { ac_close(a); return NULL; }
    return a;
}

const char *ac_kind(const AC_Archive *a) { return a ? a->kind : ""; }
size_t ac_count(const AC_Archive *a) { return a ? a->n : 0; }
const char *ac_name(const AC_Archive *a, size_t i) { return a && i < a->n ? a->e[i].name : ""; }
uint64_t ac_size(const AC_Archive *a, size_t i) { return a && i < a->n ? a->e[i].size : 0; }
int ac_is_dir(const AC_Archive *a, size_t i) { return a && i < a->n ? a->e[i].dir : 0; }
int ac_is_encrypted(const AC_Archive *a, size_t i) { return a && i < a->n ? a->e[i].enc : 0; }

int ac_read(AC_Archive *a, size_t i, uint64_t cap, uint8_t **outp, size_t *outlen, char *err, size_t errlen) {
    *outp = NULL; *outlen = 0;
    if (!a || i >= a->n) { seterr(err, errlen, "no such entry"); return 1; }
    Entry *x = &a->e[i];
    Buf out; memset(&out, 0, sizeof out); out.max = cap;
    int rc = 0;
    if (x->dir) rc = 0;
    else if (x->enc) rc = 5;
    else if (x->size > cap && a->type != T_SINGLE) rc = 3;
    else switch (a->type) {
        case T_ZIP: rc = zip_read(a, x, cap, &out); break;
        case T_7Z: rc = sz_read(a, x, cap, &out); break;
        case T_TAR:
            if (x->a > a->len || x->size > a->len - x->a) rc = 1;
            else if (!buf_reserve(&out, (size_t)x->size)) rc = 2;
            else { if (x->size) memcpy(out.p, a->data + x->a, (size_t)x->size); out.len = (size_t)x->size; }
            break;
        case T_AR:
            if (x->a > a->len || x->size > a->len - x->a) rc = 1;
            else if (!buf_reserve(&out, (size_t)x->size)) rc = 2;
            else { if (x->size) memcpy(out.p, a->data + x->a, (size_t)x->size); out.len = (size_t)x->size; }
            break;
        case T_SINGLE:
            if (a->len > cap) rc = 3;
            else if (!buf_reserve(&out, a->len)) rc = 2;
            else { memcpy(out.p, a->data, a->len); out.len = a->len; }
            break;
        default: rc = 1;
    }
    if (rc) {
        free(out.p);
        static const char *msgs[] = { "", "the data is damaged", "not enough memory", "the entry is larger than the allowed size",
                                      "this compression method is not supported", "the entry is encrypted (password needed)",
                                      "the solid 7z block is larger than 160 MB and cannot be unpacked in memory" };
        seterr(err, errlen, rc >= 0 && rc <= 6 ? msgs[rc] : "unknown error");
        return rc;
    }
    if (!out.p) out.p = (uint8_t *)malloc(1);
    if (!out.p) { seterr(err, errlen, "not enough memory"); return 2; }
    *outp = out.p; *outlen = out.len;
    return 0;
}
