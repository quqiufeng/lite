#!/usr/bin/env bash
# serve_up.sh — 把 lite 作为常驻 serve 看护起来，默认对外 0.0.0.0:8765（局域网调试用）。
#
#   ./tools/serve_up.sh start     起一个后台 supervise 循环（`/reboot` 与崩溃都能自愈）
#   ./tools/serve_up.sh stop      停（写 .stop 标记再按 pid 收，不碰别的 lite 进程）
#   ./tools/serve_up.sh restart   停→起，并校验「监听者 pid 换了 + /health ok」，不成功退非 0
#   ./tools/serve_up.sh status    pid + 探活结论 + 端口 + 最近日志
#   ./tools/serve_up.sh logs [N]  跟踪日志
#
# 环境变量：
#   LITE_SERVE_HOST  默认 0.0.0.0（**不做鉴权**，暴露面全靠 host 控；只想本机就 127.0.0.1）
#   LITE_SERVE_PORT  默认 8765
#   LITE_SERVE_DIR   workdir + 日志 + pid + .stop，默认 $HOME/.local/share/lite-serve
#                    （serve 持该目录的 mem.lock，所以别跟别的实例共用目录）
#   LITE_BIN         lite 可执行文件，默认 $ROOT/tools/lite（同树优先）→ 再退 command -v lite / $HOME/.local/bin/lite
#   LITE_SERVE_BACKOFF  非 reboot 退出的重起间隔秒，默认 5
#
# 为什么不用 systemd：AGENTS.md 禁 systemd --user；这里用 setsid + 自监督循环，等价效果。
# 为什么不 `pkill -f lite`：会误杀 TUI/别人实例，只按 pidfile 里的进程组收。
set -uo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"

HOST="${LITE_SERVE_HOST:-0.0.0.0}"
PORT="${LITE_SERVE_PORT:-8765}"
DIR="${LITE_SERVE_DIR:-$HOME/.local/share/lite-serve}"
LOG="$DIR/serve.log"
PIDF="$DIR/serve.pid"
STOPF="$DIR/.stop"
LOOPLOCK="$DIR/loop.lock"
BACKOFF="${LITE_SERVE_BACKOFF:-5}"

# 同树优先：装了 /opt/lite 又装过 ~/.local/share/lite 时，`command -v lite` 会命中
# 旧那份（PATH 里的 ~/.local/bin/lite 指旧目录），于是「unit 挂在 /opt/lite 下、跑的是
# 旧安装」——表现为新 .so 明明编好了却报 not built。所以先认 $ROOT/tools/lite。
lite_bin() {
    if [ -n "${LITE_BIN:-}" ]; then echo "$LITE_BIN"; return; fi
    if [ -x "$ROOT/tools/lite" ]; then echo "$ROOT/tools/lite"; return; fi
    command -v lite 2>/dev/null && return
    echo "$HOME/.local/bin/lite"
}

usage() { sed -n '2,28p' "$(readlink -f "$0")" | sed 's/^# \{0,1\}//'; }

alive() {
    [ -f "$PIDF" ] || return 1
    local pid; pid="$(cat "$PIDF" 2>/dev/null)"
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

port_busy() {
    # 只看「有没有人已经在听这个端口」，不判断是谁（免得依赖 ss/netstat 的差异）
    (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && { exec 3<&- 3>&-; return 0; }
    return 1
}

# 端口上那个人是谁：ss → lsof → fuser，拿不到就返回空（不猜、更不杀）。
# 用 grep -m1 / awk NR==1 而不是 `| head -1`：set -o pipefail 下 head 提前退出会让左边
# 收 SIGPIPE，值静默变空（cross.sh 里踩过，exit 141 什么都不说）。
port_owner_pid() {
    local pid
    pid="$(ss -ltnpH "sport = :$PORT" 2>/dev/null | grep -m1 -o 'pid=[0-9]*' | cut -d= -f2)"
    [ -n "${pid:-}" ] && { echo "$pid"; return 0; }
    pid="$(lsof -t -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | awk 'NR==1{print; exit}')"
    [ -n "${pid:-}" ] && { echo "$pid"; return 0; }
    pid="$(fuser -n tcp "$PORT" 2>/dev/null | tr -s ' ' '\n' | grep -m1 -E '^[0-9]+$')"
    [ -n "${pid:-}" ] && echo "$pid"
    return 0
}

# 端口上有 serve，但**不是本脚本管的那一只**（手起的 / 别的 workdir / systemd unit 拉的）。
# 以前这里只有一句「端口已被占用」，restart 照旧往下走，部署脚本照样打「已重启刷新
# schema」——于是部署看着成功、跑的却是旧进程（2026-12 在 H618 上真踩过：serve 持有的是
# 一个 `.disabled` 改名前留下的已删除 inode，版本串一模一样，光看 /health 发现不了）。
# 现在：说清是谁、怎么按 pid 收，并且绝不替用户杀别人的进程。
foreign_owner_hint() {
    local pid cmd
    pid="$(port_owner_pid)"
    echo "端口 $PORT 被占，但不是本脚本（pidfile ${PIDF}）管的那只${pid:+：pid $pid}" >&2
    if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
        cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | cut -c1-120)"
        echo "  它跑的是: ${cmd:-?}" >&2
        echo "  按 pid 收它（不动别的实例）: kill $pid   然后: $0 restart" >&2
    else
        echo "  查: ss -ltnp 'sport = :$PORT'" >&2
    fi
    echo "  或者换个端口: LITE_SERVE_PORT=8788 $0 restart" >&2
}

acquire_loop_lock() {
    # 同一 workdir 只允许一个看护循环。原先没有这道门：systemd 的 ExecStart 会起一个
    # `--loop`，而 `serve_up.sh restart`（build_arm64.sh --deploy 走的就是它）又 setsid
    # 起一个，两个 loop 各自拉 serve 抢同一个 mem.lock，输的那个每 BACKOFF 秒往日志里
    # 刷 "memory is locked by pid N"，看着像孤儿进程 —— 其实是双看护。
    # flock 随进程退出自动释放；被占时把持有者打出来再退，别硬上。
    command -v flock >/dev/null 2>&1 || return 0
    exec 9>"$LOOPLOCK" || return 0
    if ! flock -n 9; then
        echo "[$(date '+%F %T')] 已有看护循环在跑（loop.lock 被 pid $(cat "$LOOPLOCK.owner" 2>/dev/null || echo '?') 持有），本进程退出" >&2
        echo "  查: ps -eo pid,ppid,args | grep '[s]erve_up.sh --loop'" >&2
        echo "  停: systemctl is-active --quiet lite-serve && systemctl stop lite-serve  或  $0 stop" >&2
        return 1
    fi
    echo $$ > "$LOOPLOCK.owner"
    return 0
}

supervise_loop() {
    cd "$DIR" || exit 1
    acquire_loop_lock || exit 1
    export PATH="$HOME/.local/bin:$PATH"
    local bin; bin="$(lite_bin)"
    local pid self=$$
    echo "$self" > "$PIDF"
    # 父进程（setsid 前的 start）退出后这里继续；Ctrl+C 之类不该带走看护循环
    trap '' INT HUP
    while :; do
        [ -f "$STOPF" ] && { echo "[$(date '+%F %T')] stop 标记 → 退出看护"; break; }
        echo "[$(date '+%F %T')] serve 起 host=$HOST port=$PORT bin=$bin"
        LITE_SUPERVISED=1 "$bin" serve --host "$HOST" --port "$PORT" 9>&- >>"$LOG" 2>&1 &
        pid=$!
        wait "$pid"; local rc=$?
        echo "[$(date '+%F %T')] serve 退 rc=$rc"
        [ -f "$STOPF" ] && break
        # rc=75 是 /reboot（见 lua/main.lua 的 LITE_SUPERVISED 分支）→ 立刻换新进程
        if [ "$rc" -eq 75 ]; then sleep 0.3; else sleep "$BACKOFF"; fi
    done
    rm -f "$PIDF" "$STOPF"
}

cmd_start() {
    mkdir -p "$DIR"
    if alive; then echo "已在跑: pid $(cat "$PIDF")  $HOST:$PORT  (log $LOG)"; return 0; fi
    rm -f "$STOPF"
    if port_busy; then
        foreign_owner_hint
        return 1
    fi
    : > "$LOG"
    setsid nohup "$(readlink -f "$0")" --loop >>"$LOG" 2>&1 &
    local i=0
    while [ "$i" -lt 60 ]; do
        if alive && port_busy; then
            echo "已起: pid $(cat "$PIDF")  http://$HOST:$PORT  (log $LOG)"
            echo "探活: $0 status   停: $0 stop"
            return 0
        fi
        sleep 0.5; i=$((i + 1))
    done
    echo "30s 内没起来，看日志: $LOG" >&2
    tail -20 "$LOG" >&2
    return 1
}

cmd_stop() {
    if ! alive; then
        # 「没在跑」不等于「没人占端口」：手起的服务、别的 workdir 的、systemd 拉的那只
        # 都不在 pidfile 里。这里如实报出来并退非 0，别让 restart 以为已经干净了。
        if port_busy; then
            foreign_owner_hint
            return 1
        fi
        echo "没在跑（pidfile ${PIDF}）"
        rm -f "$PIDF"
        return 0
    fi
    local pid; pid="$(cat "$PIDF")"
    touch "$STOPF"
    # 看护循环在 wait 里，子进程不会自己退 → 先收整组（setsid 给了独立进程组）
    kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    local i=0
    while [ "$i" -lt 20 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.5; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
        echo "还在退，补一刀 KILL（pid $pid）"
        kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
        sleep 0.5
    fi
    rm -f "$PIDF" "$STOPF"
    echo "已停"
}

cmd_restart() {
    local old_pid old_listener
    old_pid="$(cat "$PIDF" 2>/dev/null || true)"
    old_listener="$(port_owner_pid)"
    cmd_stop || return 1
    # 端口要真放开：还有人 listen 说明旧进程没收到 TERM，硬起只会绑不上。
    local i=0
    while [ "$i" -lt 20 ] && port_busy; do sleep 0.5; i=$((i + 1)); done
    if port_busy; then
        echo "stop 之后端口 $PORT 还在听 —— 旧进程没退干净" >&2
        foreign_owner_hint
        return 1
    fi
    cmd_start || return 1
    # 起来了 ≠ 换成了新的：旧进程若没被 stop 命中（pidfile 缺失时就是这样），它还活着，
    # /health 照旧 "live":true，schema 还是旧的 —— 正是这个假成功让部署看着没问题。
    # 所以校验两件事：监听者换了 + /health 回 live。
    local new_pid new_listener health
    new_pid="$(cat "$PIDF" 2>/dev/null || true)"
    new_listener="$(port_owner_pid)"
    if [ -n "$old_listener" ] && [ "$old_listener" = "$new_listener" ]; then
        echo "重启没换成新进程：监听者还是 pid $old_listener" >&2
        return 1
    fi
    health="$(curl -sS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || true)"
    case "$health" in
        *'"live":true'*) ;;
        *)  echo "重启后 /health 不对劲: ${health:-（无应答）}" >&2
            echo "  看日志: $LOG" >&2
            return 1 ;;
    esac
    echo "重启完成: 看护 pid ${old_pid:-—} → ${new_pid:-—}，监听者 ${old_listener:-—} → ${new_listener:-—}，/health ok"
}

cmd_status() {
    echo "dir   $DIR"
    echo "addr  $HOST:$PORT   log $LOG"
    if alive; then echo "pid   $(cat "$PIDF")  (supervise 循环)"; else echo "pid   —（没在跑）"; fi
    local bin; bin="$(lite_bin)"
    if port_busy; then
        echo "port  在听"
        "$bin" serve --probe "127.0.0.1:$PORT" 2>&1 | sed 's/^/probe /'
        echo "probe exit=$?（0=wake 3=busy 4=unreachable 5=unstable）"
        curl -s --max-time 3 "http://127.0.0.1:$PORT/health" 2>/dev/null | cut -c1-300 | sed 's/^/health /'; echo
    else
        echo "port  没人听"
    fi
    [ -f "$LOG" ] && { echo "--- log tail ---"; tail -8 "$LOG"; }
}

case "${1:-status}" in
    --loop) supervise_loop ;;
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_restart ;;
    status)  cmd_status ;;
    logs)    tail -n "${2:-40}" -f "$LOG" ;;
    -h|--help|help) usage ;;
    *) echo "未知动作: $1" >&2; usage >&2; exit 2 ;;
esac
