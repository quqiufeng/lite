// ttsd -- 常驻 TTS 服务：sherpa-onnx Matcha 模型只加载一次，之后每句仅推理。
// 动机：sherpa-onnx-offline-tts 每次进程启动要 17.9s（ONNX 初始化），推理仅 ~0.2s/字。
// 协议（unix socket，一行一条）：
//   文本            -> {"ok":1,"wav":"/tmp/ttsd-N.wav","ms":123,"sr":22050}
//   PING            -> PONG
//   QUIT            -> 退出
//   可选前缀 "SPD=1.0\t文本" 调语速
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <math.h>
#include <time.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/time.h>
#include "c-api.h"

#define MAXLINE 65536
#define MAXCLI 8

static const SherpaOnnxOfflineTts *g_tts = NULL;
static volatile int g_seq = 0;

static double now_ms(void) {
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

// 写 16-bit PCM 单声道 wav
static int write_wav(const char *path, const float *s, int n, int sr) {
  FILE *f = fopen(path, "wb");
  if (!f) return -1;
  int data = n * 2, chunk = 36 + data;
  unsigned char h[44];
  memcpy(h, "RIFF", 4); h[4]=chunk; h[5]=chunk>>8; h[6]=chunk>>16; h[7]=chunk>>24;
  memcpy(h+8, "WAVEfmt ", 8);
  h[16]=16; h[17]=0; h[18]=0; h[19]=0;      // fmt chunk size 16
  h[20]=1; h[21]=0;                          // PCM
  h[22]=1; h[23]=0;                          // mono
  h[24]=sr; h[25]=sr>>8; h[26]=sr>>16; h[27]=sr>>24;
  int br = sr * 2;
  h[28]=br; h[29]=br>>8; h[30]=br>>16; h[31]=br>>24;
  h[32]=2; h[33]=0; h[34]=16; h[35]=0;       // block align 2, bits 16
  memcpy(h+36, "data", 4);
  h[40]=data; h[41]=data>>8; h[42]=data>>16; h[43]=data>>24;
  fwrite(h, 1, 44, f);
  for (int i = 0; i < n; i++) {
    float v = s[i];
    if (v > 1.0f) v = 1.0f; else if (v < -1.0f) v = -1.0f;
    short p = (short)lrintf(v * 32767.0f);
    fwrite(&p, 2, 1, f);
  }
  fclose(f);
  return 0;
}

static void json_esc(const char *src, char *dst, size_t cap) {
  size_t j = 0;
  for (size_t i = 0; src[i] && j + 8 < cap; i++) {
    unsigned char c = src[i];
    if (c == '"' || c == '\\') { dst[j++]='\\'; dst[j++]=c; }
    else if (c == '\n') { dst[j++]='\\'; dst[j++]='n'; }
    else if (c < 0x20) { j += snprintf(dst+j, cap-j, "\\u%04x", c); }
    else dst[j++] = c;
  }
  dst[j] = 0;
}

// 处理一条请求，结果写入 out
static void handle(char *line, char *out, size_t ocap) {
  // 去尾空白
  int L = strlen(line);
  while (L > 0 && (line[L-1]=='\n' || line[L-1]=='\r' || line[L-1]==' ')) line[--L] = 0;
  if (L == 0) { snprintf(out, ocap, "{\"ok\":0,\"err\":\"empty\"}"); return; }
  if (strcmp(line, "PING") == 0) { snprintf(out, ocap, "PONG"); return; }

  float speed = 1.0f;
  char *text = line;
  if (strncmp(line, "SPD=", 4) == 0) {
    char *tab = strchr(line, '\t');
    if (tab) { speed = atof(line + 4); text = tab + 1; }
  }
  if (*text == 0) { snprintf(out, ocap, "{\"ok\":0,\"err\":\"empty text\"}"); return; }

  double t0 = now_ms();
  // 旧入口 SherpaOnnxOfflineTtsGenerate() 在头里标了 deprecated；新入口 WithConfig
  // 从同一版 c-api 起就有（/opt/sherpa-onnx 与 arm sysroot 里的 .so 都导出了它），
  // 行为一致：sid/speed 透传，其余字段清零 = 库默认值。
  SherpaOnnxGenerationConfig cfg;
  memset(&cfg, 0, sizeof cfg);
  cfg.sid = 0;
  cfg.speed = speed;
  const SherpaOnnxGeneratedAudio *a =
      SherpaOnnxOfflineTtsGenerateWithConfig(g_tts, text, &cfg, NULL, NULL);
  double t1 = now_ms();
  if (!a || a->n <= 0) {
    snprintf(out, ocap, "{\"ok\":0,\"err\":\"generate failed\"}");
    if (a) SherpaOnnxDestroyOfflineTtsGeneratedAudio(a);
    return;
  }
  char wav[256];
  snprintf(wav, sizeof wav, "/tmp/ttsd-%d-%d.wav", (int)getpid(), ++g_seq);
  int rc = write_wav(wav, a->samples, a->n, a->sample_rate);
  int n = a->n, sr = a->sample_rate;
  SherpaOnnxDestroyOfflineTtsGeneratedAudio(a);
  double t2 = now_ms();
  if (rc != 0) { snprintf(out, ocap, "{\"ok\":0,\"err\":\"write wav\"}"); return; }
  char esc[4096]; json_esc(text, esc, sizeof esc);
  snprintf(out, ocap,
    "{\"ok\":1,\"wav\":\"%s\",\"ms\":%.0f,\"gen_ms\":%.0f,\"n\":%d,\"sr\":%d,\"sec\":%.2f,\"text\":\"%s\"}",
    wav, t1 - t0, t1 - t0, n, sr, (double)n / (sr > 0 ? sr : 1), esc);
}

static void serve(int fd, char *lbuf) {
  char out[MAXLINE];
  size_t used = 0;
  for (;;) {
    ssize_t r = recv(fd, lbuf + used, MAXLINE - 1 - used, 0);
    if (r <= 0) break;
    used += r;
    lbuf[used] = 0;
    char *start = lbuf, *nl;
    while ((nl = strchr(start, '\n')) != NULL) {
      *nl = 0;
      if (strcmp(start, "QUIT") == 0) { send(fd, "BYE\n", 4, 0); return; }
      handle(start, out, sizeof out);
      size_t ol = strlen(out);
      out[ol++] = '\n';
      if (send(fd, out, ol, 0) < 0) return;
      start = nl + 1;
    }
    used = strlen(start);
    if (start != lbuf) memmove(lbuf, start, used + 1);
    if (used >= MAXLINE - 1) used = 0;
  }
}

static int file_ok(const char *p) {
  struct stat st;
  return p && *p && stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

// 在 dirs[] 里拼 rel 找第一个存在的文件；都不在就留第一个拼出来的路径（报错好指路）。
static void pick_in_dirs(const char *const *dirs, int n, const char *rel,
                         char *buf, size_t cap) {
  int i;
  buf[0] = 0;
  for (i = 0; i < n; i++) {
    if (!dirs[i] || !*dirs[i]) continue;
    char cand[1024];   // 与调用方 buf 同宽：1200 会触发 -Wformat-truncation
    snprintf(cand, sizeof cand, "%s/%s", dirs[i], rel);
    if (!buf[0]) snprintf(buf, cap, "%s", cand);
    if (file_ok(cand)) { snprintf(buf, cap, "%s", cand); return; }
  }
}

int main(int argc, char **argv) {
  const char *acoustic = getenv("TTSD_ACOUSTIC");
  const char *vocoder  = getenv("TTSD_VOCODER");
  const char *lexicon  = getenv("TTSD_LEXICON");
  const char *tokens   = getenv("TTSD_TOKENS");
  const char *sock     = getenv("TTSD_SOCK");
  int threads = atoi(getenv("TTSD_THREADS") ? getenv("TTSD_THREADS") : "4");
  if (!sock) sock = "/run/ttsd.sock";
  // 模型路径多候选，顺序与 asrd.c / voice_tts.lua 一致：
  // $LITE_HOME/models > $HOME/models > /data/models。原来缺任何一个 TTSD_* 就直接
  // 退出 2（「need TTSD_ACOUSTIC/...」），等于把 unit 的绝对路径变成硬依赖：
  // 换台机器布局不同就得改 unit，忘改就 systemd 无限重启。
  static char a_buf[1024], v_buf[1024], l_buf[1024], t_buf[1024];
  if (!acoustic || !vocoder || !lexicon || !tokens) {
    static char lite_models[1024], home_models[1024];
    const char *home = getenv("HOME");
    const char *lh = getenv("LITE_HOME");
    if (!home || !*home) home = "/root";
    snprintf(home_models, sizeof home_models, "%s/models", home);
    if (lh && *lh) snprintf(lite_models, sizeof lite_models, "%s/models", lh);
    else snprintf(lite_models, sizeof lite_models, "%s/.local/share/lite/models", home);
    const char *mdirs[3] = { lite_models, home_models, "/data/models" };
    if (!acoustic) {
      pick_in_dirs(mdirs, 3, "sherpa/matcha-icefall-zh-baker/model-steps-3.onnx",
                   a_buf, sizeof a_buf);
      acoustic = a_buf;
    }
    if (!vocoder) {
      pick_in_dirs(mdirs, 3, "sherpa/vocos-22khz-univ.onnx", v_buf, sizeof v_buf);
      vocoder = v_buf;
    }
    if (!lexicon) {
      pick_in_dirs(mdirs, 3, "sherpa/matcha-icefall-zh-baker/lexicon.txt",
                   l_buf, sizeof l_buf);
      lexicon = l_buf;
    }
    if (!tokens) {
      pick_in_dirs(mdirs, 3, "sherpa/matcha-icefall-zh-baker/tokens.txt",
                   t_buf, sizeof t_buf);
      tokens = t_buf;
    }
  }
  if (!acoustic || !vocoder || !lexicon || !tokens) {
    fprintf(stderr, "need TTSD_ACOUSTIC/VOCODER/LEXICON/TOKENS\n");
    return 2;
  }
  if (!file_ok(acoustic) || !file_ok(vocoder) || !file_ok(lexicon) || !file_ok(tokens)) {
    // 缺文件就别把路径塞给 sherpa：create 会失败甚至 abort，日志只剩「重启」。
    fprintf(stderr, "ttsd: 模型缺文件：acoustic=%s vocoder=%s lexicon=%s tokens=%s\n",
            acoustic, vocoder, lexicon, tokens);
    return 2;
  }

  SherpaOnnxOfflineTtsConfig cfg;
  memset(&cfg, 0, sizeof cfg);
  cfg.model.matcha.acoustic_model = acoustic;
  cfg.model.matcha.vocoder = vocoder;
  cfg.model.matcha.lexicon = lexicon;
  cfg.model.matcha.tokens = tokens;
  cfg.model.matcha.noise_scale = 0.667f;
  cfg.model.num_threads = threads;
  cfg.model.debug = 0;
  cfg.max_num_sentences = 1;

  double t0 = now_ms();
  g_tts = SherpaOnnxCreateOfflineTts(&cfg);
  if (!g_tts) { fprintf(stderr, "create tts failed\n"); return 3; }
  fprintf(stderr, "ttsd: model loaded in %.0f ms\n", now_ms() - t0);

  unlink(sock);
  int s = socket(AF_UNIX, SOCK_STREAM, 0);
  if (s < 0) { perror("socket"); return 4; }
  struct sockaddr_un sa; memset(&sa, 0, sizeof sa);
  sa.sun_family = AF_UNIX;
  strncpy(sa.sun_path, sock, sizeof(sa.sun_path) - 1);
  if (bind(s, (struct sockaddr *)&sa, sizeof sa) < 0) { perror("bind"); return 5; }
  chmod(sock, 0666);
  if (listen(s, MAXCLI) < 0) { perror("listen"); return 6; }
  fprintf(stderr, "ttsd: listening on %s\n", sock);
  fflush(stderr);

  char *lbuf = malloc(MAXLINE);
  for (;;) {
    int c = accept(s, NULL, NULL);
    if (c < 0) continue;
    // 单线程 accept→serve 到 EOF 才接下一个：连上来不说话（被杀的 ttscli、挂住的调试
    // 连接）能把整个守护卡死，表现是「ttsd active、socket 在 listen、每句合成超时」，
    // voice_tts 会静默退回 18s 的一次性二进制——看着像「常驻没生效」。asrd 同样的坑
    // （SO_RCVTIMEO 兜底，见 asrd.c 主循环）。
    struct timeval tv; tv.tv_sec = 60; tv.tv_usec = 0;
    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    serve(c, lbuf);
    close(c);
  }
  return 0;
}
