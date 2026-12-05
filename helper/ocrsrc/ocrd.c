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
#include <sys/time.h>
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

static int file_ok(const char *p){
    return p && *p && access(p, R_OK) == 0;
}

// 路径拼接统一走这里。直接在调用点写 snprintf("%s/…") 会触发 -Wformat-truncation：
// GCC 顺着 lite_buf[1024] 算出「1023 字符的 LITE_HOME + 后缀」装不下 —— 这些路径只用来
// 试模型目录，截断的后果是「找不到模型」而不是越界，所以在这里一次说明并接受。
static void fmt_path(char *out, size_t cap, const char *dir, const char *suffix){
    int n = snprintf(out, cap, "%s%s", dir, suffix);
    if (n < 0 || (size_t)n >= cap) out[cap ? cap - 1 : 0] = 0;  // 超长就截到缓冲末尾
}

// 一个目录里三件套齐了才算数（半套模型比没模型更难查：加载阶段才炸）
static int try_dir(const char *dir, char *det, char *rec, char *keys, size_t cap){
    if (!dir || !*dir) return 0;
    fmt_path(det, cap, dir, "/ch_PP-OCRv4_det_infer.onnx");
    fmt_path(rec, cap, dir, "/ch_PP-OCRv4_rec_infer.onnx");
    fmt_path(keys, cap, dir, "/ppocr_keys_v1.txt");
    return file_ok(det) && file_ok(rec) && file_ok(keys);
}

int main(int argc, char **argv){
    // 解析顺序：argv > OCR_DET/OCR_REC/OCR_KEYS/OCR_SOCK > 自动找模型目录。
    // 早先是硬性 argc>=4 + 只读 argv，于是 unit 里三条绝对路径 + 一条 ConditionPathExists
    // 把布局钉死：换台机器（本机模型在 /data/models/ocr，盒子上在 ~/models/ocr）就得改 unit，
    // 否则服务"静默跳过"。现在跟 asrd/ttsd 一样认环境变量，argv 保留向后兼容。
    static char det_buf[1024], rec_buf[1024], keys_buf[1024];
    static char d_lite[1024], d_home[1024], lite_buf[1024];

    const char *home = getenv("HOME");
    if (!home || !*home) home = "/root";
    const char *lite = getenv("LITE_HOME");
    if (!lite || !*lite) {
        snprintf(lite_buf, sizeof lite_buf, "%s/.local/share/lite", home);
        lite = lite_buf;
    }

    const char *det  = argc > 1 ? argv[1] : getenv("OCR_DET");
    const char *rec  = argc > 2 ? argv[2] : getenv("OCR_REC");
    const char *keys = argc > 3 ? argv[3] : getenv("OCR_KEYS");
    const char *sockpath = argc > 4 ? argv[4] : getenv("OCR_SOCK");
    if (!sockpath || !*sockpath) sockpath = "/run/ocrd.sock";

    if (!det || !*det || !rec || !*rec || !keys || !*keys) {
        // 候选顺序：OCR_DIR > $LITE_HOME/models/ocr（安装版）> $HOME/models/ocr（盒子手工布局）> /data/models/ocr（本机）
        fmt_path(d_lite, sizeof d_lite, lite, "/models/ocr");
        fmt_path(d_home, sizeof d_home, home, "/models/ocr");
        const char *dirs[4];
        int n = 0;
        const char *explicit = getenv("OCR_DIR");
        if (explicit && *explicit) dirs[n++] = explicit;
        dirs[n++] = d_lite;
        dirs[n++] = d_home;
        dirs[n++] = "/data/models/ocr";
        int found = 0;
        for (int i = 0; i < n && !found; i++) {
            found = try_dir(dirs[i], det_buf, rec_buf, keys_buf, sizeof det_buf);
        }
        if (!found) {
            fprintf(stderr, "ocrd: 找不到 OCR 模型（试过 OCR_DIR、%s、%s、/data/models/ocr）；"
                    "用 OCR_DIR=… 或 argv 指定\n", d_lite, d_home);
            return 2;
        }
        det = det_buf; rec = rec_buf; keys = keys_buf;
    }

    // 模型加载阶段把 stdout/stderr 接住（libocr 会往 stdout 打诊断），
    // 加载完再放回 stderr，保证 socket 协议不被污染。
    int devnull = open("/dev/null", O_WRONLY);
    int saved_out = dup(1), saved_err = dup(2);
    if (devnull >= 0) { dup2(devnull, 1); dup2(devnull, 2); }

    ocr_simple_t *h = ocr_simple_create(det, rec, keys);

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
    // 记下自己这个 socket 文件的 inode：退出的 unlink 只该删**自己**的。
    // 否则崩溃重启时，正在退出的旧实例会把新实例刚 bind 好的 socket 删掉 ——
    // 现象是 `systemctl is-active ocrd` = active、`ss -xl` 也显示在听，但
    // /run/ocrd.sock 这个文件不存在，客户端一律 connect 失败（123 上实测踩过）。
    struct stat sock_st;
    int have_sock_st = (stat(sockpath, &sock_st) == 0);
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
        // 连上来不说话（被杀的 Python 客户端、调试时挂住的连接）会把单线程主循环
        // 永久卡死：`systemctl is-active` 还是 active、socket 也在 listen，但所有
        // 调用超时。asrd 踩过同一个坑（asrd.c 主循环的 SO_RCVTIMEO）。
        struct timeval tv; tv.tv_sec = 60; tv.tv_usec = 0;
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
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
    // 只在路径还指向自己那个 inode 时才删（见上面 bind 后的注释）
    if (have_sock_st) {
        struct stat now;
        if (stat(sockpath, &now) == 0
            && now.st_dev == sock_st.st_dev && now.st_ino == sock_st.st_ino)
            unlink(sockpath);
    }
    free(line);
    ocr_simple_destroy(h);
    fprintf(stderr, "ocrd: bye\n");
    return 0;
}
