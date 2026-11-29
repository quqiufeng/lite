// 流式（online）识别跑分：喂 wav，按 frame 逐块送，测 RTF 与文本
// 用法: onlinetest <encoder> <decoder> <joiner> <tokens> <wav> [threads]
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "c-api.h"

static double now(void) {
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
  if (argc < 6) { fprintf(stderr, "usage\n"); return 2; }
  const char *enc = argv[1], *dec = argv[2], *joi = argv[3], *tok = argv[4], *wav = argv[5];
  int th = argc > 6 ? atoi(argv[6]) : 2;

  SherpaOnnxOnlineRecognizerConfig cfg; memset(&cfg, 0, sizeof cfg);
  cfg.feat_config.sample_rate = 16000;
  cfg.feat_config.feature_dim = 80;
  cfg.model_config.transducer.encoder = enc;
  cfg.model_config.transducer.decoder = dec;
  cfg.model_config.transducer.joiner = joi;
  cfg.model_config.tokens = tok;
  cfg.model_config.num_threads = th;
  cfg.model_config.provider = "cpu";
  cfg.model_config.debug = 0;
  cfg.decoding_method = "greedy_search";
  cfg.max_active_paths = 4;
  cfg.enable_endpoint = 0;

  double t0 = now();
  const SherpaOnnxOnlineRecognizer *rec = SherpaOnnxCreateOnlineRecognizer(&cfg);
  double tload = now() - t0;
  if (!rec) { fprintf(stderr, "create failed\n"); return 1; }

  const SherpaOnnxWave *w = SherpaOnnxReadWave(wav);
  if (!w) { fprintf(stderr, "wave failed\n"); return 1; }
  int sr = w->sample_rate, n = w->num_samples;
  const float *p = w->samples;
  double dur = (double)n / sr;

  const SherpaOnnxOnlineStream *st = SherpaOnnxCreateOnlineStream(rec);
  double t1 = now();
  int chunk = sr / 5;                 // 200 ms 一块，模拟边说边送
  for (int off = 0; off < n; off += chunk) {
    int m = n - off < chunk ? n - off : chunk;
    SherpaOnnxOnlineStreamAcceptWaveform(st, sr, p + off, m);
    while (SherpaOnnxIsOnlineStreamReady(rec, st)) SherpaOnnxDecodeOnlineStream(rec, st);
  }
  SherpaOnnxOnlineStreamInputFinished(st);
  while (SherpaOnnxIsOnlineStreamReady(rec, st)) SherpaOnnxDecodeOnlineStream(rec, st);
  const SherpaOnnxOnlineRecognizerResult *r = SherpaOnnxGetOnlineStreamResult(rec, st);
  double tdec = now() - t1;

  printf("%s\nRTF=%.3f load=%.2fs frames=%d audio=%.2fs decode=%.2fs tail=%.3fs\n",
         r->text ? r->text : "", tdec / dur, tload, (int)(dur * 50), dur, tdec,
         (now() - t1) - tdec > 0 ? 0.0 : 0.0);
  SherpaOnnxDestroyOnlineRecognizerResult(r);
  SherpaOnnxDestroyOnlineStream(st);
  SherpaOnnxFreeWave(w);
  SherpaOnnxDestroyOnlineRecognizer(rec);
  return 0;
}
