// ocrd：常驻 OCR 服务。模型只加载一次，之后每个请求走 unix socket。
// 协议（一行一请求，一行一响应，文本中不含裸换行，JSON 已转义）：
//   -> 图片路径\n       <- {"x":..}|JSON数组\n
//   -> "PING"\n          <- "PONG\n"
//   -> "QUIT"\n          <- 退出
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <fcntl.h>

typedef struct ocr_simple_t ocr_simple_t;
ocr_simple_t *ocr_simple_create(const char*,const char*,const char*);
char *ocr_simple_run(ocr_simple_t*,const char*);
void ocr_simple_free(char*);
void ocr_simple_destroy(ocr_simple_t*);

#define MAXLINE (1<<16)

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int s){ (void)s; g_stop = 1; }

// 读一行（到 \n 或 EOF），返回长度，失败返回 -1
static ssize_t read_line(int fd, char *buf, size_t cap){
    size_t n = 0;
    while (n + 1 < cap) {
        char c;
        ssize_t r = read(fd, &c, 1);
        if (r == 0) break;
        if (r < 0) { if (errno == EINTR) continue; return -1; }
        if (c == '\n') break;
        buf[n++] = c;
    }
    buf[n] = 0;
    return (ssize_t)n;
}

static int write_all(int fd, const char *buf, size_t n){
    while (n > 0) {
        ssize_t w = write(fd, buf, n);
        if (w < 0) { if (errno == EINTR) continue; return -1; }
        buf += w; n -= (size_t)w;
    }
    return 0;
}

int main(int argc, char **argv){
    if (argc < 4) {
        fprintf(stderr, "usage: ocrd <det> <rec> <dict> [sock=/run/ocrd.sock]\n");
        return 2;
    }
    const char *sockpath = argc > 4 ? argv[4] : "/run/ocrd.sock";

    // 模型加载阶段把 stdout/stderr 接住（libocr 会往 stdout 打诊断），
    // 加载完再放回 stderr，保证 socket 协议不被污染。
    int devnull = open("/dev/null", O_WRONLY);
    int saved_out = dup(1), saved_err = dup(2);
    if (devnull >= 0) { dup2(devnull, 1); dup2(devnull, 2); }

    ocr_simple_t *h = ocr_simple_create(argv[1], argv[2], argv[3]);

    if (saved_out >= 0) { dup2(saved_out, 2); }  // 后续诊断走 stderr
    if (saved_err >= 0) { dup2(saved_err, 2); }
    if (saved_out >= 0) close(saved_out);
    if (saved_err >= 0) close(saved_err);
    if (devnull >= 0) close(devnull);

    if (!h) { fprintf(stderr, "ocrd: create failed\n"); return 1; }

    // socket
    unlink(sockpath);
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    if (srv < 0) { perror("socket"); return 1; }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sockpath, sizeof(addr.sun_path) - 1);
    if (bind(srv, (struct sockaddr *)&addr, sizeof addr) < 0) { perror("bind"); return 1; }
    chmod(sockpath, 0666);
    if (listen(srv, 8) < 0) { perror("listen"); return 1; }

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    signal(SIGPIPE, SIG_IGN);

    fprintf(stderr, "ocrd: ready, sock=%s pid=%d\n", sockpath, (int)getpid());

    char *line = malloc(MAXLINE);
    if (!line) return 1;
    while (!g_stop) {
        int c = accept(srv, NULL, NULL);
        if (c < 0) { if (errno == EINTR) continue; break; }
        ssize_t n = read_line(c, line, MAXLINE);
        if (n <= 0) { close(c); continue; }
        if (strcmp(line, "PING") == 0) {
            write_all(c, "PONG\n", 5);
        } else if (strcmp(line, "QUIT") == 0) {
            write_all(c, "BYE\n", 4);
            close(c);
            break;
        } else {
            char *s = ocr_simple_run(h, line);
            if (s) {
                write_all(c, s, strlen(s));
                write_all(c, "\n", 1);
                ocr_simple_free(s);
            } else {
                write_all(c, "\x01\"OCR run failed\"\n", 17);
            }
        }
        close(c);
    }
    close(srv);
    unlink(sockpath);
    free(line);
    ocr_simple_destroy(h);
    fprintf(stderr, "ocrd: bye\n");
    return 0;
}
