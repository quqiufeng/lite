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
