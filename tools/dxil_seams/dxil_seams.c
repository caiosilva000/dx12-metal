// Pure C11 reference seams for dxil_patch container inspectors & core LLVM IR passes.
// SPDX-License-Identifier: LGPL-2.1-or-later
#include "dxil_seams.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint8_t ascii_lower(uint8_t c) {
    return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + 32) : c;
}

static uint32_t read_u32_le(const uint8_t *p) {
    uint32_t v = 0;
    memcpy(&v, p, 4);
    return v;
}

static uint64_t read_u64_le(const uint8_t *p) {
    uint64_t v = 0;
    memcpy(&v, p, 8);
    return v;
}

static const uint8_t *mem_find(const uint8_t *hay, size_t hay_len,
                               const char *needle, size_t needle_len) {
    if (needle_len == 0) return hay;
    if (hay_len < needle_len) return NULL;
    for (size_t i = 0; i + needle_len <= hay_len; i++) {
        if (hay[i] == (uint8_t)needle[0] && memcmp(hay + i, needle, needle_len) == 0) {
            return hay + i;
        }
    }
    return NULL;
}

static int slice_contains(const uint8_t *s, size_t len, const char *lit) {
    return mem_find(s, len, lit, strlen(lit)) != NULL;
}

static int slice_starts_with(const uint8_t *s, size_t len, const char *lit) {
    size_t n = strlen(lit);
    return len >= n && memcmp(s, lit, n) == 0;
}

int dxil_seam_uses_cull_distance(const uint8_t *code, size_t code_len) {
    static const char name[] = "sv_culldistance";
    const size_t nlen = sizeof(name) - 1;
    if (!code || code_len < nlen) return 0;
    for (size_t i = 0; i + nlen <= code_len; i++) {
        if ((code[i] | 0x20) != 's') continue;
        int ok = 1;
        for (size_t k = 0; k < nlen; k++) {
            if (code[i + k] == 0 || ascii_lower(code[i + k]) != (uint8_t)name[k]) {
                ok = 0;
                break;
            }
        }
        if (ok) return 1;
    }
    return 0;
}

int dxil_seam_uses_i64_atomics(const uint8_t *code, size_t code_len) {
    if (!code || code_len < 32 || memcmp(code, "DXBC", 4) != 0) return 0;
    uint32_t n = read_u32_le(code + 28);
    for (uint32_t i = 0; i < n && (size_t)32 + (size_t)4 * (size_t)i + 4 <= code_len; i++) {
        uint32_t off = read_u32_le(code + 32 + (size_t)4 * (size_t)i);
        if ((size_t)off + 16 > code_len || memcmp(code + off, "SFI0", 4) != 0) continue;
        uint64_t flags = read_u64_le(code + off + 8);
        return (flags & (0x400000ull | 0x800000ull | 0x10000000ull)) != 0 ? 1 : 0;
    }
    return 0;
}

int dxil_seam_uses_tex_uav(const uint8_t *code, size_t code_len) {
    if (!code || code_len < 32 || memcmp(code, "DXBC", 4) != 0) return 0;
    uint32_t n = read_u32_le(code + 28);
    for (uint32_t i = 0; i < n && (size_t)32 + (size_t)4 * (size_t)i + 4 <= code_len; i++) {
        uint32_t off = read_u32_le(code + 32 + (size_t)4 * (size_t)i);
        if ((size_t)off + 8 > code_len) continue;
        uint32_t psize = read_u32_le(code + off + 4);
        if (memcmp(code + off, "PSV0", 4) != 0 || (size_t)off + 8 + (size_t)psize > code_len) continue;
        size_t pos = (size_t)off + 8;
        size_t end = pos + (size_t)psize;
        if (end - pos < 4) return 0;
        uint32_t info = read_u32_le(code + pos);
        if ((size_t)info > (end - pos) - 4) return 0;
        pos += 4 + (size_t)info;
        if (end - pos < 4) return 0;
        uint32_t count = read_u32_le(code + pos);
        pos += 4;
        if (!count || end - pos < 4) return 0;
        uint32_t rec = read_u32_le(code + pos);
        pos += 4;
        if (rec < 4) return 0;
        for (uint32_t r = 0; r < count && (size_t)rec <= end - pos; r++, pos += (size_t)rec) {
            uint32_t type = read_u32_le(code + pos);
            uint32_t kind = (rec >= 24) ? read_u32_le(code + pos + 16) : 0;
            if (rec >= 24 ? (type == 6 && (kind == 2 || kind == 7)) : (type == 6)) return 1;
        }
        return 0;
    }
    return 0;
}

int dxil_seam_uses_typed_buffers(const uint8_t *code, size_t code_len) {
    if (!code || code_len < 32 || memcmp(code, "DXBC", 4) != 0) return 0;
    uint32_t n = read_u32_le(code + 28);
    int has_dxil = 0;
    for (uint32_t i = 0; i < n && (size_t)32 + (size_t)4 * (size_t)i + 4 <= code_len; i++) {
        uint32_t off = read_u32_le(code + 32 + (size_t)4 * (size_t)i);
        if ((size_t)off + 8 > code_len) continue;
        uint32_t psize = read_u32_le(code + off + 4);
        if (memcmp(code + off, "DXIL", 4) == 0) has_dxil = 1;
        if (memcmp(code + off, "PSV0", 4) != 0 || (size_t)off + 8 + (size_t)psize > code_len) continue;
        size_t pos = (size_t)off + 8;
        size_t end = pos + (size_t)psize;
        if (end - pos < 4) return 1;
        uint32_t info = read_u32_le(code + pos);
        if ((size_t)info > (end - pos) - 4) return 1;
        pos += 4 + (size_t)info;
        if (end - pos < 4) return 1;
        uint32_t count = read_u32_le(code + pos);
        pos += 4;
        if (!count) return 0;
        if (end - pos < 4) return 1;
        uint32_t rec = read_u32_le(code + pos);
        pos += 4;
        if (rec < 4) return 1;
        for (uint32_t r = 0; r < count && (size_t)rec <= end - pos; r++, pos += (size_t)rec) {
            uint32_t type = read_u32_le(code + pos);
            uint32_t kind = (rec >= 24) ? read_u32_le(code + pos + 16) : 0;
            if (rec >= 24 ? (kind == 10) : (type == 3 || type == 6)) return 1;
        }
        return 0;
    }
    return !has_dxil;
}

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} Buf;

static void buf_init(Buf *b, size_t cap) {
    b->len = 0;
    b->cap = cap ? cap : 64;
    b->data = (uint8_t *)malloc(b->cap);
}

static void buf_reserve(Buf *b, size_t add) {
    if (b->len + add <= b->cap) return;
    size_t nc = b->cap * 2;
    if (nc < b->len + add) nc = b->len + add + 64;
    b->data = (uint8_t *)realloc(b->data, nc);
    b->cap = nc;
}

static void buf_push_bytes(Buf *b, const void *src, size_t n) {
    if (!n) return;
    buf_reserve(b, n);
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

static void buf_push_cstr(Buf *b, const char *s) {
    buf_push_bytes(b, s, strlen(s));
}

static void buf_push_char(Buf *b, char c) {
    buf_reserve(b, 1);
    b->data[b->len++] = (uint8_t)c;
}

static void buf_insert(Buf *b, size_t pos, const void *src, size_t n) {
    if (!n) return;
    buf_reserve(b, n);
    memmove(b->data + pos + n, b->data + pos, b->len - pos);
    memcpy(b->data + pos, src, n);
    b->len += n;
}

static void write_out(const uint8_t *src, size_t src_len,
                      uint8_t *out, size_t out_len, size_t *written) {
    if (written) *written = src_len;
    if (out && out_len > 0 && src_len > 0) {
        size_t cp = src_len < out_len ? src_len : out_len;
        memcpy(out, src, cp);
    }
}

int dxil_seam_rewrite_cull(const uint8_t *ir, size_t ir_len,
                           uint8_t *out, size_t out_len,
                           size_t *written) {
    if (written) *written = 0;
    if (!ir || ir_len < 31) return 0;
    uint8_t *low = (uint8_t *)malloc(ir_len);
    uint8_t *work = (uint8_t *)malloc(ir_len);
    if (!low || !work) {
        free(low);
        free(work);
        return 0;
    }
    for (size_t i = 0; i < ir_len; i++) {
        low[i] = ascii_lower(ir[i]);
        work[i] = ir[i];
    }
    static const char pat[] = "!\"sv_culldistance\", i8 ";
    const size_t pat_len = sizeof(pat) - 1; // 23
    int n = 0;
    for (size_t at = 0; at + pat_len <= ir_len; at += 18) {
        const uint8_t *hit = mem_find(low + at, ir_len - at, pat, pat_len);
        if (!hit) break;
        at = (size_t)(hit - low);
        if (at + 24 + 7 > ir_len) continue;
        const uint8_t *khit = mem_find(low + at + 24, ir_len - (at + 24), ", i8 7,", 7);
        if (!khit) continue;
        size_t kind = (size_t)(khit - low);
        if (kind > at + 32) continue;
        memcpy(work + kind, ", i8 6,", 7);
        memcpy(work + at, "!\"SV_ClipDistance\"", 18);
        n++;
    }
    if (n > 0) {
        write_out(work, ir_len, out, out_len, written);
    }
    free(low);
    free(work);
    return n;
}

typedef struct {
    const uint8_t *ptr;
    size_t len;
} Slice;

static Slice *split_lines_exact(const uint8_t *s, size_t len, size_t *out_count) {
    size_t cap = 32, cnt = 0;
    Slice *v = (Slice *)malloc(cap * sizeof(Slice));
    size_t a = 0;
    while (a <= len) {
        const uint8_t *nl = (a < len) ? (const uint8_t *)memchr(s + a, '\n', len - a) : NULL;
        size_t b = nl ? (size_t)(nl - s) : len;
        if (cnt == cap) {
            cap *= 2;
            v = (Slice *)realloc(v, cap * sizeof(Slice));
        }
        v[cnt].ptr = s + a;
        v[cnt].len = b - a;
        cnt++;
        a = b + 1;
    }
    *out_count = cnt;
    return v;
}

int dxil_seam_rewrite_const_div(const uint8_t *ir, size_t ir_len,
                                uint8_t *out, size_t out_len,
                                size_t *written) {
    if (written) *written = 0;
    if (!ir || ir_len == 0) return 0;
    if (!slice_contains(ir, ir_len, "udiv ") && !slice_contains(ir, ir_len, "sdiv ") &&
        !slice_contains(ir, ir_len, "urem ") && !slice_contains(ir, ir_len, "srem ")) {
        return 0;
    }
    size_t line_cnt = 0;
    Slice *lines = split_lines_exact(ir, ir_len, &line_cnt);
    Buf text;
    buf_init(&text, ir_len + 256);
    int n = 0;
    for (size_t idx = 0; idx < line_cnt; idx++) {
        const uint8_t *l = lines[idx].ptr;
        size_t llen = lines[idx].len;
        if (slice_contains(l, llen, "div ") || slice_contains(l, llen, "rem ")) {
            size_t i = 0;
            while (i < llen && (l[i] == ' ' || l[i] == '\t')) i++;
            if (i < llen && l[i] == '%') {
                const uint8_t *eq_ptr = mem_find(l + i, llen - i, " = ", 3);
                if (eq_ptr) {
                    size_t eq = (size_t)(eq_ptr - l);
                    int bad_ws = 0;
                    for (size_t q = i; q < eq; q++) {
                        if (l[q] == ' ' || l[q] == '\t') { bad_ws = 1; break; }
                    }
                    if (!bad_ws) {
                        size_t p = eq + 3;
                        if (p + 5 <= llen &&
                            (memcmp(l + p, "udiv ", 5) == 0 || memcmp(l + p, "sdiv ", 5) == 0 ||
                             memcmp(l + p, "urem ", 5) == 0 || memcmp(l + p, "srem ", 5) == 0)) {
                            size_t op_off = p;
                            p += 5;
                            int has_exact = 0;
                            if (p + 6 <= llen && memcmp(l + p, "exact ", 6) == 0) {
                                has_exact = 1;
                                p += 6;
                            }
                            if (p + 4 <= llen && memcmp(l + p, "i32 ", 4) == 0) {
                                p += 4;
                                size_t cstart = p;
                                if (p < llen && l[p] == '-') p++;
                                size_t dstart = p;
                                while (p < llen && l[p] >= '0' && l[p] <= '9') p++;
                                if (p > dstart) {
                                    size_t clen = p - cstart;
                                    while (p < llen && (l[p] == ' ' || l[p] == '\t')) p++;
                                    int is_zero = (clen == 1 && l[cstart] == '0') ||
                                                  (clen == 2 && l[cstart] == '-' && l[cstart + 1] == '0');
                                    if (!is_zero && p < llen && l[p] == ',') {
                                        p++;
                                        while (p < llen && (l[p] == ' ' || l[p] == '\t')) p++;
                                        if (p < llen && l[p] == '%') {
                                            size_t rstart = p;
                                            while (p < llen && l[p] != ',' && l[p] != ' ' &&
                                                   l[p] != '\t' && l[p] != '\r') {
                                                p++;
                                            }
                                            if (p > rstart + 1) {
                                                char numbuf[32];
                                                snprintf(numbuf, sizeof(numbuf), "%d", n++);
                                                // line 1
                                                buf_push_bytes(&text, l, i);
                                                buf_push_cstr(&text, "%__cdiv_a.");
                                                buf_push_cstr(&text, numbuf);
                                                buf_push_cstr(&text, " = call i32 @dx.op.unary.i32(i32 30, i32 ");
                                                buf_push_bytes(&text, l + cstart, clen);
                                                buf_push_cstr(&text, ")\n");
                                                // line 2
                                                buf_push_bytes(&text, l, i);
                                                buf_push_cstr(&text, "%__cdiv_b.");
                                                buf_push_cstr(&text, numbuf);
                                                buf_push_cstr(&text, " = call i32 @dx.op.unary.i32(i32 30, i32 %__cdiv_a.");
                                                buf_push_cstr(&text, numbuf);
                                                buf_push_cstr(&text, ")\n");
                                                // line 3
                                                buf_push_bytes(&text, l, i);
                                                buf_push_bytes(&text, l + i, eq - i);
                                                buf_push_cstr(&text, " = ");
                                                buf_push_bytes(&text, l + op_off, 4);
                                                if (has_exact) buf_push_cstr(&text, " exact");
                                                buf_push_cstr(&text, " i32 %__cdiv_b.");
                                                buf_push_cstr(&text, numbuf);
                                                buf_push_cstr(&text, ", ");
                                                buf_push_bytes(&text, l + rstart, p - rstart);
                                                buf_push_bytes(&text, l + p, llen - p);
                                                buf_push_char(&text, '\n');
                                                continue;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        buf_push_bytes(&text, l, llen);
        buf_push_char(&text, '\n');
    }
    free(lines);
    if (!n) {
        free(text.data);
        return 0;
    }
    size_t out_line_cnt = 0;
    Slice *out_lines = split_lines_exact(text.data, text.len > 0 ? text.len - 1 : 0, &out_line_cnt);
    int has_decl = 0;
    char attr_rn[64] = {0};
    for (size_t idx = 0; idx < out_line_cnt; idx++) {
        const uint8_t *l = out_lines[idx].ptr;
        size_t llen = out_lines[idx].len;
        if (!has_decl && slice_contains(l, llen, "declare i32 @dx.op.unary.i32(")) {
            has_decl = 1;
        }
        if (attr_rn[0] == '\0' && slice_starts_with(l, llen, "attributes #") &&
            slice_contains(l, llen, "nounwind") && slice_contains(l, llen, "readnone")) {
            const uint8_t *sp = (llen > 11) ? (const uint8_t *)memchr(l + 11, ' ', llen - 11) : NULL;
            if (sp) {
                size_t alen = (size_t)(sp - (l + 11));
                if (alen + 2 < sizeof(attr_rn)) {
                    attr_rn[0] = ' ';
                    memcpy(attr_rn + 1, l + 11, alen);
                    attr_rn[1 + alen] = '\0';
                }
            }
        }
    }
    free(out_lines);
    if (!has_decl) {
        char decl[128];
        snprintf(decl, sizeof(decl), "declare i32 @dx.op.unary.i32(i32, i32)%s\n", attr_rn);
        size_t dlen = strlen(decl);
        const uint8_t *at = mem_find(text.data, text.len, "\ndeclare ", 9);
        if (at) {
            buf_insert(&text, (size_t)(at - text.data) + 1, decl, dlen);
        } else {
            at = mem_find(text.data, text.len, "\nattributes #", 13);
            if (at) {
                buf_insert(&text, (size_t)(at - text.data) + 1, decl, dlen);
            } else {
                buf_push_bytes(&text, decl, dlen);
            }
        }
    }
    write_out(text.data, text.len, out, out_len, written);
    free(text.data);
    return n;
}

static long label_of_line(const char *l, size_t len) {
    if (len >= 10 && memcmp(l, "; <label>:", 10) == 0) {
        return strtol(l + 10, NULL, 10);
    }
    if (len > 0 && isdigit((unsigned char)l[0])) {
        char *e = NULL;
        long n = strtol(l, &e, 10);
        if (e && *e == ':') return n;
    }
    return -1;
}

typedef struct {
    char *key;
    char *val;
} DefEntry;

static const char *defs_find(const DefEntry *defs, size_t cnt, const char *key) {
    for (size_t i = cnt; i > 0; i--) {
        if (strcmp(defs[i - 1].key, key) == 0) return defs[i - 1].val;
    }
    return NULL;
}

static int long_set_has(const long *arr, size_t cnt, long v) {
    for (size_t i = 0; i < cnt; i++) {
        if (arr[i] == v) return 1;
    }
    return 0;
}

static int is_counted_loop(const char *br, const DefEntry *defs, size_t def_cnt) {
    char c[64] = {0}, v[64] = {0};
    long k = 0;
    const char *def_c = NULL, *inc = NULL;
    if (sscanf(br, "  br i1 %63[^,]", c) != 1) return 0;
    def_c = defs_find(defs, def_cnt, c);
    if (!def_c) return 0;
    if (sscanf(def_c, "icmp eq i32 %63[^,], %ld", v, &k) != 2) return 0;
    inc = defs_find(defs, def_cnt, v);
    if (!inc) return 0;
    size_t ilen = strlen(inc);
    return ilen > 3 && strncmp(inc, "add ", 4) == 0 && strcmp(inc + ilen - 3, ", 1") == 0;
}

int dxil_seam_rewrite_ps_returns(const uint8_t *ir, size_t ir_len,
                                 uint8_t *out, size_t out_len,
                                 size_t *written) {
    if (written) *written = 0;
    if (!ir || ir_len == 0) return 0;
    const uint8_t *def_p = mem_find(ir, ir_len, "\ndefine void @", 14);
    if (!def_p) return 0;
    size_t def = (size_t)(def_p - ir);
    const uint8_t *end_p = mem_find(ir + def, ir_len - def, "\n}\n", 3);
    if (!end_p) return 0;
    size_t end = (size_t)(end_p - ir);
    const uint8_t *body = ir + def;
    size_t body_len = end - def;

    static const char *const deriv[] = {
        "@dx.op.sample.", "@dx.op.sampleBias.", "@dx.op.sampleCmp.", "@dx.op.sampleCmpBias.",
        "@dx.op.calculateLOD.", "@dx.op.unary.f32(i32 83,", "@dx.op.unary.f32(i32 84,",
        "@dx.op.unary.f32(i32 85,", "@dx.op.unary.f32(i32 86,", "@dx.op.unary.f16(i32 8"
    };
    int any = 0;
    for (size_t d = 0; d < sizeof(deriv) / sizeof(deriv[0]); d++) {
        if (slice_contains(body, body_len, deriv[d])) { any = 1; break; }
    }
    if (!any) return 0;

    size_t line_cnt = 0;
    Slice *lines = split_lines_exact(body, body_len, &line_cnt);
    char **c_lines = (char **)malloc(line_cnt * sizeof(char *));
    DefEntry *defs = (DefEntry *)malloc((line_cnt + 1) * sizeof(DefEntry));
    size_t def_cnt = 0;
    for (size_t i = 0; i < line_cnt; i++) {
        c_lines[i] = (char *)malloc(lines[i].len + 1);
        memcpy(c_lines[i], lines[i].ptr, lines[i].len);
        c_lines[i][lines[i].len] = '\0';
        if (lines[i].len > 4 && c_lines[i][2] == '%') {
            const uint8_t *eq_p = mem_find(lines[i].ptr, lines[i].len, " = ", 3);
            if (eq_p && (size_t)(eq_p - lines[i].ptr) >= 2) {
                size_t eq_off = (size_t)(eq_p - lines[i].ptr);
                size_t klen = eq_off - 2;
                size_t vlen = lines[i].len - (eq_off + 3);
                defs[def_cnt].key = (char *)malloc(klen + 1);
                memcpy(defs[def_cnt].key, c_lines[i] + 2, klen);
                defs[def_cnt].key[klen] = '\0';
                defs[def_cnt].val = (char *)malloc(vlen + 1);
                memcpy(defs[def_cnt].val, c_lines[i] + eq_off + 3, vlen);
                defs[def_cnt].val[vlen] = '\0';
                def_cnt++;
            }
        }
    }

    long *rets = (long *)malloc((line_cnt + 1) * sizeof(long));
    size_t ret_cnt = 0;
    long cur = 0;
    int abort_loop = 0;
    for (size_t i = 0; i < line_cnt; i++) {
        const char *l = c_lines[i];
        size_t llen = lines[i].len;
        long lbl = label_of_line(l, llen);
        if (lbl >= 0) cur = lbl;
        if (llen == 10 && memcmp(l, "  ret void", 10) == 0 && !long_set_has(rets, ret_cnt, cur)) {
            rets[ret_cnt++] = cur;
        }
        if (llen < 5 || memcmp(l, "  br ", 5) != 0) continue;
        const uint8_t *md_p = mem_find(lines[i].ptr, llen, ", !", 3);
        size_t br_len = md_p ? (size_t)(md_p - lines[i].ptr) : llen;
        char *br = (char *)malloc(br_len + 1);
        memcpy(br, l, br_len);
        br[br_len] = '\0';
        size_t pos_at = 0;
        while (pos_at + 7 <= br_len) {
            const uint8_t *hit = mem_find((const uint8_t *)br + pos_at, br_len - pos_at, "label %", 7);
            if (!hit) break;
            size_t hit_off = (size_t)(hit - (const uint8_t *)br);
            if (strtol(br + hit_off + 7, NULL, 10) <= cur && !is_counted_loop(br, defs, def_cnt)) {
                abort_loop = 1;
                break;
            }
            pos_at = hit_off + 7;
        }
        free(br);
        if (abort_loop) break;
    }

    int n = 0;
    Buf body_out;
    buf_init(&body_out, body_len + 256);
    if (!abort_loop) {
        for (size_t i = 0; i < line_cnt; i++) {
            const char *l = c_lines[i];
            long a = -1, b = -1;
            char cond[64] = {0};
            if (strncmp(l, "  br i1 ", 8) == 0 &&
                sscanf(l, "  br i1 %63[^,], label %%%ld, label %%%ld", cond, &a, &b) == 3 &&
                long_set_has(rets, ret_cnt, a) != long_set_has(rets, ret_cnt, b)) {
                char tmp[256];
                if (long_set_has(rets, ret_cnt, b)) {
                    snprintf(tmp, sizeof(tmp),
                             "  %%rtd.%d = xor i1 %s, true\n"
                             "  call void @dx.op.discard(i32 82, i1 %%rtd.%d)\n"
                             "  br label %%%ld\n",
                             n, cond, n, a);
                } else {
                    snprintf(tmp, sizeof(tmp),
                             "  call void @dx.op.discard(i32 82, i1 %s)\n"
                             "  br label %%%ld\n",
                             cond, b);
                }
                buf_push_cstr(&body_out, tmp);
                n++;
                continue;
            }
            buf_push_bytes(&body_out, l, lines[i].len);
            buf_push_char(&body_out, '\n');
        }
    }

    for (size_t i = 0; i < def_cnt; i++) {
        free(defs[i].key);
        free(defs[i].val);
    }
    free(defs);
    for (size_t i = 0; i < line_cnt; i++) free(c_lines[i]);
    free(c_lines);
    free(lines);
    free(rets);

    if (!n) {
        free(body_out.data);
        return 0;
    }
    if (body_out.len > 0) body_out.len--; // pop trailing '\n'

    Buf text;
    buf_init(&text, ir_len + 256);
    buf_push_bytes(&text, ir, def);
    buf_push_bytes(&text, body_out.data, body_out.len);
    buf_push_bytes(&text, ir + end, ir_len - end);
    free(body_out.data);

    if (!slice_contains(text.data, text.len, "declare void @dx.op.discard(")) {
        const uint8_t *at = mem_find(text.data, text.len, "\nattributes ", 12);
        if (!at) at = mem_find(text.data, text.len, "\n!", 2);
        if (!at) {
            free(text.data);
            return 0;
        }
        static const char disc_decl[] =
            "declare void @dx.op.discard(i32, i1) #95\n\nattributes #95 = { nounwind }\n";
        buf_insert(&text, (size_t)(at - text.data) + 1, disc_decl, sizeof(disc_decl) - 1);
    }

    write_out(text.data, text.len, out, out_len, written);
    free(text.data);
    return n;
}
