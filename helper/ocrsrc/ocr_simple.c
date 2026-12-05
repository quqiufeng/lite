// libocr_simple.so — PP-OCRv4 det+rec on ONNX Runtime C API.
// ABI: 与 lua/ffi/ocr.lua 期望一致
//   ocr_simple_t *ocr_simple_create(const char *det, const char *rec, const char *dict);
//   char *ocr_simple_run(ocr_simple_t *h, const char *image_path);
//   void  ocr_simple_free(char *s);
//   void  ocr_simple_destroy(ocr_simple_t *h);
// 返回 JSON 数组 [{"x":..,"y":..,"w":..,"h":..,"text":".."}, ...]
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <onnxruntime_c_api.h>

#define DET_LIMIT      960
#define DET_THRESH     0.30f
#define BOX_THRESH     0.50f
#define UNCLIP_RATIO   1.6f
#define REC_H          48
#define REC_MAX_W      320
#define REC_CHUNK_W    1920
#define REC_HARD_MAX_W 1920
#define MAX_BOXES      2000

typedef struct {
    OrtSession *sess;
    char *in_name, *out_name;
} model_t;

typedef struct ocr_simple_t {
    const OrtApi *g;
    OrtEnv *env;
    OrtMemoryInfo *mem;
    OrtSessionOptions *opt;
    model_t det, rec;
    char **chars;
    int nchars;          // 字典条目数（不含 blank/space 的额外位置）
    int nclass;          // 类别数（含 blank + space）
} ocr_simple_t;

/* ---------- 工具 ---------- */
static unsigned char *load_image(const char *path, int *w, int *h, int *comp) {
    int n = 0;
    unsigned char *data = stbi_load(path, w, h, &n, 3);
    if (!data) fprintf(stderr, "[ocr] image load failed: %s\n", path);
    if (comp) *comp = n;
    return data;
}

static void resize_bilinear_u8(const unsigned char *src, int sw, int sh,
                               unsigned char *dst, int dw, int dh) {
    for (int y = 0; y < dh; y++) {
        float fy = (y + 0.5f) * sh / dh - 0.5f;
        int y0 = (int)floorf(fy);
        float wy = fy - y0;
        int y1 = y0 + 1;
        if (y0 < 0) y0 = 0;
        if (y1 >= sh) y1 = sh - 1;
        if (y0 >= sh) y0 = sh - 1;
        for (int x = 0; x < dw; x++) {
            float fx = (x + 0.5f) * sw / dw - 0.5f;
            int x0 = (int)floorf(fx);
            float wx = fx - x0;
            int x1 = x0 + 1;
            if (x0 < 0) x0 = 0;
            if (x1 >= sw) x1 = sw - 1;
            if (x0 >= sw) x0 = sw - 1;
            for (int c = 0; c < 3; c++) {
                float a = src[(y0 * sw + x0) * 3 + c] * (1 - wx) + src[(y0 * sw + x1) * 3 + c] * wx;
                float b = src[(y1 * sw + x0) * 3 + c] * (1 - wx) + src[(y1 * sw + x1) * 3 + c] * wx;
                float v = a * (1 - wy) + b * wy;
                dst[(y * dw + x) * 3 + c] = (unsigned char)(v + 0.5f);
            }
        }
    }
}

/* ORT 的 STATUS 系列函数都返回 OrtStatus* 且带 __attribute__((warn_unused_result))：
   直接忽略返回值既是编译告警，也是把错误吞掉（`(void)` 强转并不能消这个告警）。
   统一走这个检查点：打印一次、释放 status、返回 -1。 */
static int ort_ok(struct ocr_simple_t *h, OrtStatus *st, const char *what) {
    if (!st) return 0;
    fprintf(stderr, "[ocr] %s: %s\n", what, h->g->GetErrorMessage(st));
    h->g->ReleaseStatus(st);
    return -1;
}

static int load_model(struct ocr_simple_t *h, model_t *m, const char *path, int threads) {
    OrtStatus *st = h->g->CreateSession(h->env, path, h->opt, &m->sess);
    if (st) {
        fprintf(stderr, "[ocr] load %s: %s\n", path, h->g->GetErrorMessage(st));
        h->g->ReleaseStatus(st);
        return -1;
    }
    OrtAllocator *al = NULL;
    /* 失败时 m->sess 已经挂在 h 上，caller 的 destroy 会释放，这里只管报错。 */
    if (ort_ok(h, h->g->GetAllocatorWithDefaultOptions(&al), "allocator") ||
        ort_ok(h, h->g->SessionGetInputName(m->sess, 0, al, &m->in_name), "input name") ||
        ort_ok(h, h->g->SessionGetOutputName(m->sess, 0, al, &m->out_name), "output name"))
        return -1;
    (void)threads;
    return 0;
}

static int run_model(struct ocr_simple_t *h, model_t *m, float *data,
                     int64_t *shape, int64_t *out_dims, int max_out_dims,
                     float **out_data) {
    const OrtApi *g = h->g;
    OrtValue *in = NULL, *out = NULL;
    OrtStatus *st;
    OrtTensorTypeAndShapeInfo *info = NULL;
    int ok = -1;

    st = g->CreateTensorWithDataAsOrtValue(h->mem, data, (size_t)(shape[0] * shape[1] * shape[2] * shape[3]) * sizeof(float),
                                           shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in);
    if (st) { fprintf(stderr, "[ocr] tensor: %s\n", g->GetErrorMessage(st)); g->ReleaseStatus(st); return -1; }
    const char *ins[] = { m->in_name };
    const char *outs[] = { m->out_name };
    st = g->Run(m->sess, NULL, ins, (const OrtValue *const *)&in, 1, outs, 1, &out);
    if (st) { fprintf(stderr, "[ocr] run: %s\n", g->GetErrorMessage(st)); g->ReleaseStatus(st); goto done; }
    if (g->GetTensorTypeAndShape(out, &info)) goto done;
    size_t nd = 0;
    if (ort_ok(h, g->GetDimensionsCount(info, &nd), "dims count")) goto done;
    if ((int)nd > max_out_dims) goto done;
    if (ort_ok(h, g->GetDimensions(info, out_dims, nd), "dims")) goto done;
    float *p = NULL;
    if (g->GetTensorMutableData(out, (void **)&p)) goto done;
    *out_data = p;
    ok = (int)nd;
done:
    if (info) g->ReleaseTensorTypeAndShapeInfo(info);
    if (out) {
        /* out 仍持有数据指针，调用方用完前不能释放 -> 由 caller 通过 out 释放。
           这里把 out 挂到静态槽里，保证数据生命周期到下一次 run。 */
        static OrtValue *keep = NULL;
        if (keep) { const OrtApi *gg = h->g; gg->ReleaseValue(keep); }
        keep = out;
    } else if (in) {
        /* nothing */
    }
    if (in) g->ReleaseValue(in);
    return ok;
}

/* ---------- DB 后处理 ---------- */
typedef struct { int x0, y0, x1, y1; float score; } box_t;

static int db_postprocess(const float *prob, int w, int h, float sx, float sy,
                          box_t *out, int maxout) {
    size_t npix = (size_t)w * h;
    unsigned char *bin = malloc(npix);
    int *rows = calloc((size_t)h, sizeof(int));
    int *cols = calloc((size_t)w, sizeof(int));
    if (!bin || !rows || !cols) { free(bin); free(rows); free(cols); return 0; }
    for (size_t i = 0; i < npix; i++) bin[i] = prob[i] > DET_THRESH ? 1 : 0;
    for (int y = 0; y < h; y++) {
        int c = 0;
        const unsigned char *r = bin + (size_t)y * w;
        for (int x = 0; x < w; x++) c += r[x];
        rows[y] = c;
    }

    int n = 0;
    int y = 0;
    while (y < h && n < maxout) {
        /* 粗分块：连续 3 行全空才算块结束（先拿到段落/文本块） */
        while (y < h && rows[y] == 0) y++;
        if (y >= h) break;
        int by0 = y, gap = 0;
        while (y < h) {
            if (rows[y] > 0) { gap = 0; y++; }
            else { if (++gap >= 3) break; y++; }
        }
        int by1 = y - gap;
        if (by1 - by0 < 3) continue;

        /* 块内再切行：密集排版里行间常有 1-2 px 浅墨，用相对阈值找行间低谷 */
        int rowmax = 0;
        for (int yy = by0; yy < by1; yy++) if (rows[yy] > rowmax) rowmax = rows[yy];
        int lthr = rowmax / 12;                 /* ~8% 峰值以下算行间空白 */
        if (lthr < 1) lthr = 1;

        int yy = by0;
        while (yy < by1 && n < maxout) {
            while (yy < by1 && rows[yy] <= lthr) yy++;
            if (yy >= by1) break;
            int ly0 = yy;
            while (yy < by1 && rows[yy] > lthr) yy++;
            int ly1 = yy;
            if (ly1 - ly0 < 3) continue;        /* 笔画的上下零星细条丢掉 */

            int bh = ly1 - ly0;
            memset(cols, 0, sizeof(int) * (size_t)w);
            for (int t = ly0; t < ly1; t++) {
                const unsigned char *r = bin + (size_t)t * w;
                for (int x = 0; x < w; x++) cols[x] += r[x];
            }
            int gapmin = bh / 3;
            if (gapmin < 10) gapmin = 10;       /* 中文正文没有词间空格，别切碎 */
            int x = 0;
            while (x < w && n < maxout) {
                while (x < w && cols[x] == 0) x++;
                if (x >= w) break;
                int x0 = x, g = 0;
                while (x < w) {
                    if (cols[x] > 0) { g = 0; x++; }
                    else { if (++g >= gapmin) break; x++; }
                }
                int x1 = x - g;
                if (x1 - x0 < 3) continue;
                double sum = 0;
                for (int t = ly0; t < ly1; t++) {
                    const float *p = prob + (size_t)t * w;
                    for (int xx = x0; xx < x1; xx++) sum += p[xx];
                }
                float score = (float)(sum / ((double)(x1 - x0) * (ly1 - ly0)));
                if (score < 0.32f) continue;
                float bw = (float)(x1 - x0), bhh = (float)(ly1 - ly0);
                if (bw / bhh > 100.0f || bhh / bw > 12.0f) continue;
                float d = bw * bhh * UNCLIP_RATIO / (2 * (bw + bhh));
                box_t b;
                b.x0 = (int)floorf((x0 - d) / sx);
                b.y0 = (int)floorf((ly0 - d) / sy);
                b.x1 = (int)ceilf((x1 + d) / sx);
                b.y1 = (int)ceilf((ly1 + d) / sy);
                b.score = score;
                out[n++] = b;
            }
        }
    }
    free(bin); free(rows); free(cols);
    return n;
}

/* ---------- JSON ---------- */
typedef struct { char *buf; size_t len, cap; } sbuf_t;

static void sb_put(sbuf_t *s, const char *t) {
    size_t n = strlen(t);
    if (s->len + n + 1 > s->cap) {
        size_t nc = s->cap ? s->cap * 2 : 4096;
        while (nc < s->len + n + 1) nc *= 2;
        s->buf = realloc(s->buf, nc);
        s->cap = nc;
    }
    memcpy(s->buf + s->len, t, n);
    s->len += n;
    s->buf[s->len] = 0;
}

static void sb_put_escaped(sbuf_t *s, const char *t) {
    char tmp[8];
    for (const unsigned char *p = (const unsigned char *)t; *p; p++) {
        if (*p == '"' || *p == '\\') {
            tmp[0] = '\\'; tmp[1] = (char)*p; tmp[2] = 0;
            sb_put(s, tmp);
        } else if (*p < 0x20) {
            snprintf(tmp, sizeof tmp, "\\u%04x", *p);
            sb_put(s, tmp);
        } else {
            tmp[0] = (char)*p; tmp[1] = 0;
            sb_put(s, tmp);
        }
    }
}

/* ---------- 对外 API ---------- */
void ocr_simple_destroy(ocr_simple_t *h);
ocr_simple_t *ocr_simple_create(const char *det, const char *rec, const char *dict) {
    const OrtApi *g = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!g) return NULL;
    struct ocr_simple_t *h = calloc(1, sizeof *h);
    if (!h) return NULL;
    h->g = g;
    OrtStatus *st = g->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "ocr", &h->env);
    if (st) { fprintf(stderr, "[ocr] env: %s\n", g->GetErrorMessage(st)); g->ReleaseStatus(st); free(h); return NULL; }
    if (ort_ok(h, g->CreateSessionOptions(&h->opt), "session options") ||
        ort_ok(h, g->SetSessionGraphOptimizationLevel(h->opt, ORT_ENABLE_ALL), "graph opt level") ||
        ort_ok(h, g->SetIntraOpNumThreads(h->opt, 4), "intra threads") ||
        ort_ok(h, g->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &h->mem), "cpu mem info")) {
        ocr_simple_destroy(h);
        return NULL;
    }

    if (load_model(h, &h->det, det, 4) || load_model(h, &h->rec, rec, 4)) {
        ocr_simple_destroy(h);
        return NULL;
    }

    FILE *f = fopen(dict, "rb");
    if (!f) { fprintf(stderr, "[ocr] dict open failed: %s\n", dict); ocr_simple_destroy(h); return NULL; }
    int cap = 8192, n = 0;
    h->chars = calloc(cap, sizeof(char *));
    char line[1024];
    while (fgets(line, sizeof line, f) && n < cap) {
        size_t L = strlen(line);
        while (L > 0 && (line[L - 1] == '\n' || line[L - 1] == '\r')) line[--L] = 0;
        char *s = malloc(L + 1);
        memcpy(s, line, L + 1);
        h->chars[n++] = s;
    }
    fclose(f);
    h->nchars = n;
    h->nclass = n + 2;   // blank + space
    fprintf(stderr, "[ocr] dict %d chars, %d classes\n", n, h->nclass);
    return h;
}

void ocr_simple_destroy(ocr_simple_t *h) {
    if (!h) return;
    const OrtApi *g = h->g;
    if (h->det.sess) g->ReleaseSession(h->det.sess);
    if (h->rec.sess) g->ReleaseSession(h->rec.sess);
    if (h->mem) g->ReleaseMemoryInfo(h->mem);
    if (h->opt) g->ReleaseSessionOptions(h->opt);
    if (h->env) g->ReleaseEnv(h->env);
    for (int i = 0; i < h->nchars; i++) free(h->chars[i]);
    free(h->chars);
    free(h);
}

void ocr_simple_free(char *s) { free(s); }

static int rec_infer(struct ocr_simple_t *h, const unsigned char *strip, int sw, int sh,
                     char *text, size_t textsz) {
    float *in = malloc(sizeof(float) * 3 * (size_t)sh * sw);
    if (!in) return -1;
    for (int y = 0; y < sh; y++)
        for (int x = 0; x < sw; x++)
            for (int c = 0; c < 3; c++)
                in[(c * (size_t)sh + y) * sw + x] = (strip[((size_t)y * sw + x) * 3 + c] / 255.0f - 0.5f) / 0.5f;
    int64_t shape[4] = { 1, 3, sh, sw };
    int64_t dims[8];
    float *out = NULL;
    int nd = run_model(h, &h->rec, in, shape, dims, 8, &out);
    free(in);
    if (nd < 3 || !out) return -1;
    int T = (int)dims[nd - 2], Cfull = (int)dims[nd - 1];
    int C = Cfull > h->nclass ? h->nclass : Cfull;
    size_t pos = strlen(text);
    int prev = -1;
    for (int t = 0; t < T; t++) {
        const float *p = out + (size_t)t * Cfull;
        int best = 0;
        float bv = p[0];
        for (int c = 1; c < C; c++) if (p[c] > bv) { bv = p[c]; best = c; }
        if (best == prev) continue;
        prev = best;
        if (best <= 0) continue;
        const char *ch = (best <= h->nchars) ? h->chars[best - 1] : " ";
        size_t L = strlen(ch);
        if (pos + L + 1 < textsz) { memcpy(text + pos, ch, L); pos += L; text[pos] = 0; }
    }
    text[pos] = 0;
    return 0;
}

// 裁切 + 等比缩放到高 48；超宽按 CHUNK_W 切片识别（PP-OCRv4 rec 训练宽度 320，太宽会糊）
static void rec_one(struct ocr_simple_t *h, const unsigned char *img, int w, int hgt,
                    box_t *b, char *text, size_t textsz) {
    int x0 = b->x0 < 0 ? 0 : b->x0, y0 = b->y0 < 0 ? 0 : b->y0;
    int x1 = b->x1 > w ? w : b->x1, y1 = b->y1 > hgt ? hgt : b->y1;
    int cw = x1 - x0, ch = y1 - y0;
    text[0] = 0;
    if (cw < 3 || ch < 2) return;

    unsigned char *crop = malloc((size_t)cw * ch * 3);
    if (!crop) return;
    for (int y = 0; y < ch; y++)
        memcpy(crop + (size_t)y * cw * 3, img + ((size_t)(y0 + y) * w + x0) * 3, (size_t)cw * 3);

    int th = REC_H;
    int rw = (int)((float)th * cw / ch + 0.5f);
    if (rw < 4) rw = 4;
    if (rw > REC_HARD_MAX_W) rw = REC_HARD_MAX_W;   // 极长行先整体压缩，避免爆内存
    unsigned char *strip = malloc((size_t)rw * th * 3);
    if (!strip) { free(crop); return; }
    resize_bilinear_u8(crop, cw, ch, strip, rw, th);
    free(crop);

    if (rw <= REC_CHUNK_W) {
        rec_infer(h, strip, rw, th, text, textsz);
    } else {
        int step = REC_CHUNK_W - 40;                 // 40px 重叠，免得切断字
        unsigned char *slice = malloc((size_t)REC_CHUNK_W * th * 3);
        if (slice) {
            for (int sx = 0; sx < rw; sx += step) {
                int take = rw - sx < REC_CHUNK_W ? rw - sx : REC_CHUNK_W;
                if (take < 8) break;
                for (int y = 0; y < th; y++)
                    memcpy(slice + (size_t)y * REC_CHUNK_W * 3,
                           strip + ((size_t)y * rw + sx) * 3, (size_t)take * 3);
                rec_infer(h, slice, take, th, text, textsz);
                if (sx + take >= rw) break;
            }
            free(slice);
        }
    }
    free(strip);
}
char *ocr_simple_run(ocr_simple_t *h, const char *image_path) {
    if (!h || !image_path) return NULL;
    int w = 0, hgt = 0, comp = 0;
    unsigned char *img = load_image(image_path, &w, &hgt, &comp);
    if (!img) return NULL;

    /* det 预处理 */
    float sc = 1.0f;
    int maxside = w > hgt ? w : hgt;
    if (maxside > DET_LIMIT) sc = (float)DET_LIMIT / maxside;
    int dw = (int)(w * sc / 32.0f + 0.5f) * 32;
    int dh = (int)(hgt * sc / 32.0f + 0.5f) * 32;
    if (dw < 32) dw = 32;
    if (dh < 32) dh = 32;
    float sx = (float)dw / w, sy = (float)dh / hgt;

    unsigned char *rs = malloc((size_t)dw * dh * 3);
    resize_bilinear_u8(img, w, hgt, rs, dw, dh);
    static const float mean_[3] = { 0.485f, 0.456f, 0.406f };
    static const float std_[3] = { 0.229f, 0.224f, 0.225f };
    float *din = malloc(sizeof(float) * 3 * (size_t)dw * dh);
    for (int y = 0; y < dh; y++)
        for (int x = 0; x < dw; x++)
            for (int c = 0; c < 3; c++)
                din[(c * dh + y) * dw + x] = (rs[((size_t)y * dw + x) * 3 + c] / 255.0f - mean_[c]) / std_[c];
    free(rs);

    int64_t shape[4] = { 1, 3, dh, dw };
    int64_t dims[8];
    float *prob = NULL;
    int nd = run_model(h, &h->det, din, shape, dims, 8, &prob);
    free(din);
    box_t boxes[MAX_BOXES];
    int nb = 0;
    if (nd == 4 && prob) {
        int ph = (int)dims[2], pw = (int)dims[3];
        if (getenv("OCR_DUMP")) {
            FILE *df = fopen("/root/det.pgm", "wb");
            fprintf(df, "P5\n%d %d\n255\n", pw, ph);
            for (int i = 0; i < pw * ph; i++) fputc((int)(prob[i] * 255.0f), df);
            fclose(df);
            fprintf(stderr, "[ocr] dump %dx%d\n", pw, ph);
        }
        nb = db_postprocess(prob, pw, ph, sx * pw / (float)dw, sy * ph / (float)dh, boxes, MAX_BOXES);
    }

    sbuf_t sb = { 0 };
    sb_put(&sb, "[");
    char text[4096];
    int emitted = 0;
    for (int i = 0; i < nb; i++) {
        text[0] = 0;
        rec_one(h, img, w, hgt, &boxes[i], text, sizeof text);
        if (!text[0]) continue;
        int bx = boxes[i].x0 < 0 ? 0 : boxes[i].x0;
        int by = boxes[i].y0 < 0 ? 0 : boxes[i].y0;
        int bxx = boxes[i].x1 > w ? w : boxes[i].x1;
        int byy = boxes[i].y1 > hgt ? hgt : boxes[i].y1;
        char head[128];
        snprintf(head, sizeof head, "%s{\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,\"text\":\"",
                 emitted ? "," : "", bx, by, bxx - bx, byy - by);
        sb_put(&sb, head);
        sb_put_escaped(&sb, text);
        sb_put(&sb, "\"}");
        emitted++;
    }
    sb_put(&sb, "]");
    free(img);
    return sb.buf;
}
