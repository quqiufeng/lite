// asrd -- 常驻 ASR 服务：SenseVoice int8 模型只加载一次，之后每句仅推理。
// 动机：sherpa-onnx-offline 每次进程启动要 ~12s（906M/int8 239M 的 ONNX 初始化），
//       而实测推理 RTF 仅 0.78/线程2 —— 每次重载模型等于把 4 秒语音拖成 15 秒。
// 协议（unix socket，一行一条，一行回一条 JSON）：
//   <wav 路径>   -> {"ok":1,"text":"请帮我记一下，明天下午3点开项目评审会。","ms":3120}
//   PING         -> PONG
//   QUIT         -> 退出
// 环境变量：ASR_MODEL / ASR_TOKENS / ASR_THREADS / ASR_SOCK / ASR_LANG / ASR_ITN
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <math.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/time.h>
#include "c-api.h"

#define MAXLINE 4096

static const SherpaOnnxOfflineRecognizer *g_rec = NULL;

// ---- 流式（online）通道 ----------------------------------------------
// 动机：离线 SenseVoice 必须等整段说完才能算（RTF≈0.95，4s 语音要 3.4s）；
//       流式 zipformer-14M RTF≈0.27 且能边收边解，说话期间就把字算完了，
//       尾静音一判定就能立刻出结果，延迟只剩"等尾静音"的时间。
// 协议：SBEGIN -> SA <裸pcm路径> -> SA ... -> SF
static double now_ms(void);
static void json_esc(const char *src, char *dst, size_t cap);
static float *read_raw_pcm(const char *path, int32_t *out_n);
// 定义在下面（模型路径解析），但 online_init() 先用：不前置声明 C99 会当成
// 隐式声明 int()，随后 static 定义就「跟前面的非 static 声明冲突」直接编不过。
static int file_ok(const char *p);
static void pick_in_dirs(const char *const *dirs, int n, const char *rel,
                         char *buf, size_t cap);
static const SherpaOnnxOnlineRecognizer *g_onl = NULL;
static const SherpaOnnxOnlineStream *g_ost = NULL;
static char g_otext[8192];

static int online_init(void) {
  const char *enc = getenv("ASR_ONLINE_ENC");
  const char *dec = getenv("ASR_ONLINE_DEC");
  const char *joi = getenv("ASR_ONLINE_JOIN");
  const char *tok = getenv("ASR_ONLINE_TOKENS");
  const char *thr = getenv("ASR_ONLINE_THREADS");
  // 流式模型同理多候选：unit 里那四个绝对路径只是「一二三号盒子当前的布局」，
  // 不设就按 $LITE_HOME/models > $HOME/models > /data/models 找同一个目录。
  static char e_buf[1024], d_buf[1024], j_buf[1024], t_buf[1024];
  if (!enc || !dec || !joi || !tok) {
    static char lite_models[1024], home_models[1024];
    const char *home = getenv("HOME");
    const char *lh = getenv("LITE_HOME");
    if (!home || !*home) home = "/root";
    snprintf(home_models, sizeof home_models, "%s/models", home);
    if (lh && *lh) snprintf(lite_models, sizeof lite_models, "%s/models", lh);
    else snprintf(lite_models, sizeof lite_models, "%s/.local/share/lite/models", home);
    const char *mdirs[3] = { lite_models, home_models, "/data/models" };
    // 两个已知目录名都试；第一个有 tokens.txt 的就是它
    const char *subs[2] = {
      "stream/sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23",
      "stream"
    };
    int i;
    for (i = 0; i < 2 && (!tok || !*tok || !file_ok(tok)); i++) {
      char rel[512];
      snprintf(rel, sizeof rel, "%s/tokens.txt", subs[i]);
      pick_in_dirs(mdirs, 3, rel, t_buf, sizeof t_buf);
      if (!file_ok(t_buf)) continue;
      tok = t_buf;
      char r2[512];
      snprintf(r2, sizeof r2, "%s/encoder-epoch-99-avg-1.int8.onnx", subs[i]);
      pick_in_dirs(mdirs, 3, r2, e_buf, sizeof e_buf);
      snprintf(r2, sizeof r2, "%s/decoder-epoch-99-avg-1.int8.onnx", subs[i]);
      pick_in_dirs(mdirs, 3, r2, d_buf, sizeof d_buf);
      snprintf(r2, sizeof r2, "%s/joiner-epoch-99-avg-1.int8.onnx", subs[i]);
      pick_in_dirs(mdirs, 3, r2, j_buf, sizeof j_buf);
      if (!enc || !*enc) enc = e_buf;
      if (!dec || !*dec) dec = d_buf;
      if (!joi || !*joi) joi = j_buf;
      break;
    }
  }
  if (!enc || !dec || !joi || !tok) return -1;
  if (!file_ok(enc) || !file_ok(dec) || !file_ok(joi) || !file_ok(tok)) {
    // 文件不在就别把路径塞给 sherpa：它会在 create 里直接 abort/段错误，
    // 整个守护退出 → systemd 无限重启，日志里只剩「重启」看不出为什么。
    fprintf(stderr, "asrd: online=off（流式模型缺文件：%s）\n",
            !file_ok(enc) ? enc : !file_ok(dec) ? dec : !file_ok(joi) ? joi : tok);
    return -1;
  }
  SherpaOnnxOnlineRecognizerConfig cfg;
  memset(&cfg, 0, sizeof cfg);
  cfg.feat_config.sample_rate = 16000;
  cfg.feat_config.feature_dim = 80;
  cfg.model_config.transducer.encoder = enc;
  cfg.model_config.transducer.decoder = dec;
  cfg.model_config.transducer.joiner = joi;
  cfg.model_config.tokens = tok;
  cfg.model_config.num_threads = thr ? atoi(thr) : 2;
  cfg.model_config.provider = "cpu";
  cfg.decoding_method = "greedy_search";
  cfg.max_active_paths = 4;
  cfg.enable_endpoint = 0;
  double t0 = now_ms();
  g_onl = SherpaOnnxCreateOnlineRecognizer(&cfg);
  if (!g_onl) return -1;
  fprintf(stderr, "asrd: online=on load=%.0fms threads=%d\n",
          now_ms() - t0, cfg.model_config.num_threads);
  return 0;
}

static void online_reset(void) {
  if (g_ost) { SherpaOnnxDestroyOnlineStream(g_ost); g_ost = NULL; }
  g_otext[0] = 0;
}

// 追加一块裸 s16le 16k 单声道 pcm 并解到底，返回当前假设
static int online_accept(const char *path, char *out, size_t cap, double *ms) {
  if (!g_onl) return -1;
  int32_t n = 0;
  float *pcm = read_raw_pcm(path, &n);
  if (!pcm || n <= 0) { if (pcm) free(pcm); return -1; }
  if (!g_ost) g_ost = SherpaOnnxCreateOnlineStream(g_onl);
  double t0 = now_ms();
  SherpaOnnxOnlineStreamAcceptWaveform(g_ost, 16000, pcm, n);
  free(pcm);
  while (SherpaOnnxIsOnlineStreamReady(g_onl, g_ost))
    SherpaOnnxDecodeOnlineStream(g_onl, g_ost);
  const SherpaOnnxOnlineRecognizerResult *r = SherpaOnnxGetOnlineStreamResult(g_onl, g_ost);
  *ms = now_ms() - t0;
  if (r && r->text) { json_esc(r->text, g_otext, sizeof g_otext); json_esc(r->text, out, cap); }
  else out[0] = 0;
  if (r) SherpaOnnxDestroyOnlineRecognizerResult(r);
  return 0;
}

static double now_ms(void) {
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static void json_esc(const char *src, char *dst, size_t cap) {
  size_t j = 0;
  for (size_t i = 0; src[i] && j + 8 < cap; i++) {
    unsigned char c = (unsigned char)src[i];
    if (c == '"' || c == '\\') { dst[j++] = '\\'; dst[j++] = (char)c; }
    else if (c == '\n') { dst[j++] = '\\'; dst[j++] = 'n'; }
    else if (c == '\r') { dst[j++] = '\\'; dst[j++] = 'r'; }
    else if (c == '\t') { dst[j++] = '\\'; dst[j++] = 't'; }
    else if (c < 0x20) { j += (size_t)snprintf(dst + j, cap - j, "\\u%04x", c); }
    else dst[j++] = (char)c;
  }
  dst[j] = 0;
}

// 识别一个 wav 文件；返回 0 成功
// 掐掉首尾静音：分段器收尾时必然带 1.5s 尾静音（等 TAIL 判定），
// 送进模型等于白算 1.5s×RTF≈1.2s；这里按 20ms 窗 RMS 找首尾有声点。
static int32_t trim_silence(const float *in, int32_t n, int32_t *off) {
  const int32_t W = 320;            // 20ms @16k
  const float THR = 0.006f;         // ≈ -44 dBFS
  int32_t frames = n / W;
  int32_t first = -1, last = -1;
  for (int32_t k = 0; k < frames; k++) {
    double s = 0.0;
    const float *p = in + (int32_t)k * W;
    for (int32_t i = 0; i < W; i++) s += (double)p[i] * p[i];
    if (sqrt(s / W) >= THR) { if (first < 0) first = k; last = k; }
  }
  if (first < 0) { *off = 0; return n; }         // 全静音：原样交给模型（出空串）
  int32_t a = (int32_t)(first - 5) * W; if (a < 0) a = 0;          // 留 100ms 余量
  int32_t b = (int32_t)(last + 6) * W;  if (b > n) b = n;
  *off = a;
  return b - a;
}

// 读裸 s16le 16k mono，转 float（省掉调用方 ffmpeg 转 wav 的 0.8s）
static float *read_raw_pcm(const char *path, int32_t *out_n) {
  FILE *f = fopen(path, "rb");
  if (!f) return NULL;
  fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
  if (sz < 2) { fclose(f); return NULL; }
  int32_t n = (int32_t)(sz / 2);
  short *buf = malloc((size_t)n * sizeof(short));
  if (!buf) { fclose(f); return NULL; }
  size_t rd = fread(buf, 2, (size_t)n, f);
  fclose(f);
  n = (int32_t)rd;
  float *fl = malloc((size_t)n * sizeof(float));
  if (!fl) { free(buf); return NULL; }
  for (int32_t i = 0; i < n; i++) fl[i] = (float)buf[i] / 32768.0f;
  free(buf);
  *out_n = n;
  return fl;
}

static int recognize(const char *wav, char *out, size_t cap, double *ms) {
  size_t plen = strlen(wav);
  if (plen > 4 && strcmp(wav + plen - 4, ".pcm") == 0) {
    int32_t n = 0;
    float *pcm = read_raw_pcm(wav, &n);
    if (!pcm || n <= 0) { if (pcm) free(pcm); return -1; }
    int32_t off = 0;
    int32_t m = trim_silence(pcm, n, &off);
    double t0 = now_ms();
    const SherpaOnnxOfflineStream *s = SherpaOnnxCreateOfflineStream(g_rec);
    SherpaOnnxAcceptWaveformOffline(s, 16000, pcm + off, m);
    SherpaOnnxDecodeOfflineStream(g_rec, s);
    const SherpaOnnxOfflineRecognizerResult *r = SherpaOnnxGetOfflineStreamResult(s);
    *ms = now_ms() - t0;
    if (r && r->text) json_esc(r->text, out, cap); else out[0] = 0;
    SherpaOnnxDestroyOfflineRecognizerResult(r);
    SherpaOnnxDestroyOfflineStream(s);
    free(pcm);
    return 0;
  }
  const SherpaOnnxWave *wave = SherpaOnnxReadWave(wav);
  if (!wave || !wave->samples || wave->num_samples <= 0) {
    if (wave) SherpaOnnxFreeWave(wave);
    return -1;
  }
  const float *samples = wave->samples;
  int32_t n = wave->num_samples, sr = wave->sample_rate;

  int32_t off = 0;
  int32_t m = trim_silence(samples, n, &off);
  double t0 = now_ms();
  const SherpaOnnxOfflineStream *s = SherpaOnnxCreateOfflineStream(g_rec);
  SherpaOnnxAcceptWaveformOffline(s, sr, samples + off, m);
  SherpaOnnxDecodeOfflineStream(g_rec, s);
  const SherpaOnnxOfflineRecognizerResult *r = SherpaOnnxGetOfflineStreamResult(s);
  *ms = now_ms() - t0;

  if (r && r->text) json_esc(r->text, out, cap);
  else out[0] = 0;

  SherpaOnnxDestroyOfflineRecognizerResult(r);
  SherpaOnnxDestroyOfflineStream(s);
  SherpaOnnxFreeWave(wave);
  return 0;
}

static void handle(char *line, char *resp, size_t cap) {
  while (*line == ' ' || *line == '\t') line++;
  size_t L = strlen(line);
  while (L && (line[L-1] == '\n' || line[L-1] == '\r' || line[L-1] == ' ')) line[--L] = 0;
  if (L == 0) { snprintf(resp, cap, "{\"ok\":0,\"err\":\"empty\"}"); return; }
  if (strcmp(line, "PING") == 0) { snprintf(resp, cap, "PONG"); return; }
  if (strcmp(line, "QUIT") == 0) { snprintf(resp, cap, "BYE"); return; }

  // ---- 流式通道 ----
  if (strcmp(line, "SBEGIN") == 0) {
    if (!g_onl) { snprintf(resp, cap, "{\"ok\":0,\"err\":\"online_off\"}"); return; }
    online_reset();
    g_ost = SherpaOnnxCreateOnlineStream(g_onl);
    snprintf(resp, cap, "{\"ok\":1}");
    return;
  }
  if (strcmp(line, "SR") == 0) { online_reset(); snprintf(resp, cap, "{\"ok\":1}"); return; }
  if (strncmp(line, "SA ", 3) == 0) {
    char text[8192]; double ms = 0;
    if (online_accept(line + 3, text, sizeof text, &ms) != 0) {
      snprintf(resp, cap, "{\"ok\":0,\"err\":\"online_failed\"}");
      return;
    }
    snprintf(resp, cap, "{\"ok\":1,\"text\":\"%s\",\"ms\":%d}", text, (int)(ms + 0.5));
    return;
  }
  if (strcmp(line, "SF") == 0) {
    if (!g_onl || !g_ost) { snprintf(resp, cap, "{\"ok\":0,\"err\":\"no_stream\"}"); return; }
    double t0 = now_ms();
    SherpaOnnxOnlineStreamInputFinished(g_ost);
    while (SherpaOnnxIsOnlineStreamReady(g_onl, g_ost))
      SherpaOnnxDecodeOnlineStream(g_onl, g_ost);
    const SherpaOnnxOnlineRecognizerResult *r = SherpaOnnxGetOnlineStreamResult(g_onl, g_ost);
    char text[8192];
    if (r && r->text) json_esc(r->text, text, sizeof text); else text[0] = 0;
    double ms = now_ms() - t0;
    if (r) SherpaOnnxDestroyOnlineRecognizerResult(r);
    online_reset();
    snprintf(resp, cap, "{\"ok\":1,\"text\":\"%s\",\"ms\":%d}", text, (int)(ms + 0.5));
    return;
  }

  char text[8192]; double ms = 0;
  if (recognize(line, text, sizeof text, &ms) != 0) {
    snprintf(resp, cap, "{\"ok\":0,\"err\":\"read_wave_failed\"}");
    return;
  }
  // 文本里可能含引号（已转义），直接拼
  snprintf(resp, cap, "{\"ok\":1,\"text\":\"%s\",\"ms\":%d}", text, (int)(ms + 0.5));
}

// ---- 模型路径解析：显式环境变量 > 候选目录 ----------------------------------
// 顺序与 ocrd.c / lua/ffi/ocr.lua 对齐：$LITE_HOME/models > $HOME/models > /data/models。
// 只认 $HOME/models/sensevoice 的话，换台盒子（模型放 $LITE_HOME 或 /data/models）
// 就得改 unit —— 「多候选探测，不靠 export 一堆变量」是这份代码的约定。
static int file_ok(const char *p) {
  struct stat st;
  return p && *p && stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

// 在 dirs[] 里拼 rel 找第一个存在的文件；都不在就返回第一个拼出来的路径
// （这样后续报错能指到「本该在哪」，而不是一个空串）。
static void pick_in_dirs(const char *const *dirs, int n, const char *rel,
                         char *buf, size_t cap) {
  int i;
  buf[0] = 0;
  for (i = 0; i < n; i++) {
    if (!dirs[i] || !*dirs[i]) continue;
    if (!buf[0]) snprintf(buf, cap, "%s/%s", dirs[i], rel);
    char cand[1024];   // 与调用方 buf 同宽：1200 会触发 -Wformat-truncation
    snprintf(cand, sizeof cand, "%s/%s", dirs[i], rel);
    if (file_ok(cand)) { snprintf(buf, cap, "%s", cand); return; }
  }
}

int main(void) {
  const char *model = getenv("ASR_MODEL");
  const char *tokens = getenv("ASR_TOKENS");
  const char *sockpath = getenv("ASR_SOCK");
  const char *lang = getenv("ASR_LANG");
  const char *itn = getenv("ASR_ITN");
  const char *thr = getenv("ASR_THREADS");
  // 兜底路径别再写 /root：root 之外跑（普通用户 / 换 home）就 silently 指向不存在的模型，
  // 表现是 asrd 起来但每次识别都 read_wave_failed 之外还先报模型加载失败。
  static char model_buf[1024], tokens_buf[1024];
  static char lite_models[1024], home_models[1024];
  const char *home = getenv("HOME");
  const char *lh = getenv("LITE_HOME");
  if (!home || !*home) home = "/root";
  snprintf(home_models, sizeof home_models, "%s/models", home);
  if (lh && *lh) snprintf(lite_models, sizeof lite_models, "%s/models", lh);
  else snprintf(lite_models, sizeof lite_models, "%s/.local/share/lite/models", home);
  const char *mdirs[3] = { lite_models, home_models, "/data/models" };
  if (!model) {
    pick_in_dirs(mdirs, 3, "sensevoice/model.int8.onnx", model_buf, sizeof model_buf);
    if (!file_ok(model_buf))  // 非量化版也认，免得非要把 model.int8.onnx 改名
      pick_in_dirs(mdirs, 3, "sensevoice/model.onnx", model_buf, sizeof model_buf);
    model = model_buf;
  }
  if (!tokens) {
    pick_in_dirs(mdirs, 3, "sensevoice/tokens.txt", tokens_buf, sizeof tokens_buf);
    tokens = tokens_buf;
  }
  if (!file_ok(model) || !file_ok(tokens))
    fprintf(stderr, "asrd: [WARN] 模型/词表不在（试过 %s、%s、/data/models）；"
                    "用 ASR_MODEL / ASR_TOKENS 指过去\n", lite_models, home_models);
  if (!sockpath) sockpath = "/run/asrd.sock";
  if (!lang) lang = "auto";

  signal(SIGPIPE, SIG_IGN);

  SherpaOnnxOfflineRecognizerConfig cfg;
  memset(&cfg, 0, sizeof cfg);
  cfg.feat_config.sample_rate = 16000;
  cfg.feat_config.feature_dim = 80;
  cfg.model_config.sense_voice.model = model;
  cfg.model_config.sense_voice.language = lang;
  cfg.model_config.sense_voice.use_itn = (itn && atoi(itn) == 0) ? 0 : 1;
  cfg.model_config.tokens = tokens;
  cfg.model_config.num_threads = thr ? atoi(thr) : 2;
  cfg.model_config.provider = "cpu";
  cfg.decoding_method = "greedy_search";
  cfg.max_active_paths = 4;

  double t0 = now_ms();
  g_rec = SherpaOnnxCreateOfflineRecognizer(&cfg);
  if (!g_rec) { fprintf(stderr, "asrd: create recognizer failed\n"); return 1; }
  fprintf(stderr, "asrd: model=%s threads=%d lang=%s itn=%d load=%.0fms\n",
          model, cfg.model_config.num_threads, lang, cfg.model_config.sense_voice.use_itn,
          now_ms() - t0);

  online_init();

  unlink(sockpath);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) { perror("socket"); return 1; }
  struct sockaddr_un addr; memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  snprintf(addr.sun_path, sizeof addr.sun_path, "%s", sockpath);
  if (bind(fd, (struct sockaddr *)&addr, sizeof addr) < 0) { perror("bind"); return 1; }
  chmod(sockpath, 0666);
  if (listen(fd, 8) < 0) { perror("listen"); return 1; }
  fprintf(stderr, "asrd: listening on %s\n", sockpath);

  for (;;) {
    int c = accept(fd, NULL, NULL);
    if (c < 0) continue;
    // 主循环是 accept → 服务到 EOF 才 accept 下一个：一个连上来不说话的客户端（被杀的
    // asrctl、调试时挂住的连接）能把整个守护进程卡死，之后 PING 也排队，表现是
    // 「asrd active、socket 在 listen、但所有调用都超时」。加读超时兜底（asrctl 每次调用
    // 新连一个连接，帧间隔不会走同一个连接，60s 足够）。
    struct timeval tv; tv.tv_sec = 60; tv.tv_usec = 0;
    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    FILE *f = fdopen(c, "r+");
    if (!f) { close(c); continue; }
    char line[MAXLINE], resp[16384];
    while (fgets(line, sizeof line, f)) {
      handle(line, resp, sizeof resp);
      fprintf(f, "%s\n", resp);
      fflush(f);
      if (strcmp(resp, "BYE") == 0) { fclose(f); goto done; }
    }
    fclose(f);
  }
done:
  SherpaOnnxDestroyOfflineRecognizer(g_rec);
  unlink(sockpath);
  return 0;
}
