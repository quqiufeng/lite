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
  const SherpaOnnxGeneratedAudio *a = SherpaOnnxOfflineTtsGenerate(g_tts, text, 0, speed);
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

int main(int argc, char **argv) {
  const char *acoustic = getenv("TTSD_ACOUSTIC");
  const char *vocoder  = getenv("TTSD_VOCODER");
  const char *lexicon  = getenv("TTSD_LEXICON");
  const char *tokens   = getenv("TTSD_TOKENS");
  const char *sock     = getenv("TTSD_SOCK");
  int threads = atoi(getenv("TTSD_THREADS") ? getenv("TTSD_THREADS") : "4");
  if (!sock) sock = "/run/ttsd.sock";
  if (!acoustic || !vocoder || !lexicon || !tokens) {
    fprintf(stderr, "need TTSD_ACOUSTIC/VOCODER/LEXICON/TOKENS\n");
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
    serve(c, lbuf);
    close(c);
  }
  return 0;
}
