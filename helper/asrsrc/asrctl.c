// asrctl — 往 asrd 发一行命令并打印回复（流式通道每帧调用，不能起 python：那要 40ms）
// 用法: asrctl "SA /path/x.pcm"    输出: {"ok":1,"text":"...","ms":n}
//       asrctl SBEGIN / SF / SR / PING
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>

int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: asrctl <cmd>\n"); return 2; }
  const char *sock = getenv("ASR_SOCK");
  if (!sock || !*sock) sock = "/run/asrd.sock";
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return 1;
  struct sockaddr_un a; memset(&a, 0, sizeof a);
  a.sun_family = AF_UNIX;
  snprintf(a.sun_path, sizeof a.sun_path, "%s", sock);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) < 0) return 2;

  char line[4096];
  size_t n = 0;
  for (int i = 1; i < argc && n < sizeof line - 2; i++) {
    int w = snprintf(line + n, sizeof line - n - 2, "%s%s", i > 1 ? " " : "", argv[i]);
    if (w <= 0) break;
    n += (size_t)w;
  }
  line[n++] = '\n';
  if (write(fd, line, n) != (ssize_t)n) { close(fd); return 3; }

  char buf[65536];
  size_t got = 0;
  ssize_t r;
  while (got < sizeof buf - 1 && (r = read(fd, buf + got, sizeof buf - 1 - got)) > 0) {
    got += (size_t)r;
    if (buf[got - 1] == '\n') break;
  }
  close(fd);
  if (got && buf[got - 1] == '\n') got--;
  buf[got] = 0;
  if (strcmp(buf, "PONG") == 0 || strcmp(buf, "BYE") == 0) { puts(buf); return 0; }
  fputs(buf, stdout);
  return buf[0] == '{' ? 0 : 4;
}
