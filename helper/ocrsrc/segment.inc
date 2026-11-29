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
        while (y < h && rows[y] == 0) y++;
        if (y >= h) break;
        int y0 = y, gap = 0;
        while (y < h) {
            if (rows[y] > 0) { gap = 0; y++; }
            else { if (++gap >= 3) break; y++; }
        }
        int y1 = y - gap;                       // 半开区间 [y0,y1)
        if (y1 - y0 < 3) continue;

        int bh = y1 - y0;
        memset(cols, 0, sizeof(int) * (size_t)w);
        for (int yy = y0; yy < y1; yy++) {
            const unsigned char *r = bin + (size_t)yy * w;
            for (int x = 0; x < w; x++) cols[x] += r[x];
        }
        int gapmin = bh / 3;
        if (gapmin < 10) gapmin = 10;           // 中文正文没有词间空格，别切碎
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
            for (int yy = y0; yy < y1; yy++) {
                const float *p = prob + (size_t)yy * w;
                for (int xx = x0; xx < x1; xx++) sum += p[xx];
            }
            float score = (float)(sum / ((double)(x1 - x0) * (y1 - y0)));
            if (score < 0.32f) continue;
            float bw = (float)(x1 - x0), bhh = (float)(y1 - y0);
            if (bw / bhh > 45.0f || bhh / bw > 12.0f) continue;
            float d = bw * bhh * UNCLIP_RATIO / (2 * (bw + bhh));
            box_t b;
            b.x0 = (int)floorf((x0 - d) / sx);
            b.y0 = (int)floorf((y0 - d) / sy);
            b.x1 = (int)ceilf((x1 + d) / sx);
            b.y1 = (int)ceilf((y1 + d) / sy);
            b.score = score;
            out[n++] = b;
        }
    }
    free(bin); free(rows); free(cols);
    return n;
}
