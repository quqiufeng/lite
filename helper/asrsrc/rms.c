// lite-rms <frame.pcm>  -> 打印 s16le 单声道整帧的 RMS 振幅（整数）
// 存在理由：语音模式每 0.5s 帧要算一次 RMS，原来用 `od -An -td2 | awk`
// 在 A53 上单帧要 0.2~0.4s，远超帧长，采集循环严重落后实时（实测落后 15s）。
// 这里用 C 一次遍历，单帧 ~1ms。
#include <stdio.h>
#include <stdlib.h>
#include <math.h>

int main(int argc, char **argv) {
  if (argc < 2) { printf("0\n"); return 1; }
  FILE *f = fopen(argv[1], "rb");
  if (!f) { printf("0\n"); return 1; }
  short buf[8192];
  double s = 0.0; long k = 0;
  size_t n;
  while ((n = fread(buf, 2, sizeof buf / 2, f)) > 0) {
    for (size_t i = 0; i < n; i++) { double v = buf[i]; s += v * v; }
    k += (long)n;
  }
  fclose(f);
  printf("%ld\n", k ? (long)lrint(sqrt(s / (double)k)) : 0L);
  return 0;
}
