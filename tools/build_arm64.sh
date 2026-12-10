#!/usr/bin/env bash
# lite arm64 交叉编译一键入口（x86_64 宿主编 → aarch64 目标跑）。
#
# 定位：这是「门面」，重活仍在 tools/cross.sh（cmake + 产物架构对账）。
# 为什么要多一层：
#   交叉编译的失败模式几乎都在「前置」和「出口」两端 —— sysroot 没造、造错断链、
#   编出来是 x86、打包时 BUILD_DIR 忘指导致包里混宿主 .so。这些都不是 cmake 的
#   职责，每次手敲一遍环境变量必然漏一项，所以钉成一个脚本。
#
# 与本机编译的分工（别混）：
#   tools/build.sh       ← 给当前机器编，产物 build/，本机 lite 直接用
#   tools/build_arm64.sh ← 给盒子编，产物 build-arm64/，本机 build/ 一字节不碰
#
# sysroot 不是仓库内容（约 2GB，含目标机系统库），放仓库外：默认探 ~/arm64-sysroot-236
# （bookworm / glibc 2.36，发布底线 GLIBC≤2.35 靠它），没有再退 ~/arm64-sysroot。
# 没有就 --fetch-sysroot <host> 从目标机 rsync 一份（只读远端，只写本机目录）。
#
# 用法: ./tools/build_arm64.sh [选项]
set -euo pipefail

# 根目录那个 build_arm64.sh 是软链，$0 指向软链本身 → dirname 是仓库根，
# 再 /.. 就跑到上一级了（曾报 tools/cross.sh 不存在）。先解软链再取仓库根。
SELF="$(readlink -f "$0")"
ROOT="$(cd "$(dirname "$SELF")/.." && pwd)"

usage() {
    cat <<'EOF'
用法: tools/build_arm64.sh [选项]
只管「编 arm64 的二进制和 .so」，下面是全部选项，不给就只编不打包不部署。

  --arch arm64|armv7     目标架构（默认 arm64）
  --sysroot DIR          系统库根（默认 $LITE_SYSROOT，未设则探 ~/arm64-sysroot-236
                         再退 ~/arm64-sysroot）
  --fetch-sysroot HOST   先从目标机 rsync 一份 sysroot（约 2GB，断链软链会重指）
  --jobs N               并行度（默认 nproc）
  --clean                先删产物目录（cmake 缓存残留是「绿着错架构」的头号原因）
  --package              编完顺带打包成 dist/lite-linux-<arch>.tar.gz
                         sysroot 里有 onnxruntime 就自动随包（自足，约 +34MB），
                         不想带就加 --no-ort
  --no-ort               打包时不带 libonnxruntime（目标机须自备，包小一半）
  --deploy HOST          打包后 scp + 远端 tools/install.sh 覆盖安装（会动目标机）
                         装成功后**清掉安装包**（本机 dist/ 与目标机 /root/ 各一份，
                         共约 85M），要留包排查或拷给别人加 LITE_KEEP_PACKAGE=1。
                         HOST 不写 user@ 就按 root@（LITE_DEPLOY_USER 可改）：裸 IP
                         不套 ssh config 别名块的 User，不补就报 scp: Connection closed
  --lua-only             跳过编译与打包，只把本机 lua/ 和 helper/ 里的 *.lua 送到
                         --deploy 指定的机器（纯 Lua 改动这么走，省一次全量交叉编）
  -h, --help

产物：build-arm64/liblite_{cache,html,image,tui,capture}.so 等，出口逐个验 ELF
      e_machine（arm64=183 / armv7=40），不对就整条失败，不留「编成功了但跑不了」。

--lua-only 只搬 .lua，绝不搬 .so 和 .json：目标机上 helper/*.so 是那块板子自己用
gcc 编的 arm64 二进制，本机同名文件是 x86 的，整目录同步过去会覆盖成「加载成功、
一调用就 attempt to call field 'call' (a nil value)」。.json 是 native 给本地 .so
配的描述，同理不能过去。搬完逐个 md5 对账，再按需重启 serve（serve 不重启就看不到
新工具 schema —— 清单启动时扫一次并 memo）。
EOF
}

ARCH="arm64"
# sysroot 挑哪份：LITE_SYSROOT 显式给了就用它；否则按「能用的先」探：
# arm64-sysroot-236（bookworm / glibc 2.36，发布底线 GLIBC≤2.35 靠它）→ arm64-sysroot。
# 探存在而不是写死名字：换基线只挪目录，不改脚本。**别把顺序倒回来**——那份 2.41 的树
# 链接期才炸（ld 找不到 /lib/ld-linux-aarch64.so.1），报错离原因隔着几百行编译输出。
if [ -z "${LITE_SYSROOT:-}" ]; then
    if [ -d "$HOME/arm64-sysroot-236" ]; then
        LITE_SYSROOT="$HOME/arm64-sysroot-236"
    elif [ -d "$HOME/arm64-sysroot" ]; then
        LITE_SYSROOT="$HOME/arm64-sysroot"
    fi
fi
SYSROOT="${LITE_SYSROOT:-$HOME/arm64-sysroot}"
JOBS="$(nproc)"
CLEAN=0
DO_PACKAGE=0
LUA_ONLY=0
NO_ORT=0
FETCH_HOST=""
DEPLOY_HOST=""

while [ $# -gt 0 ]; do
    case "$1" in
        --arch)         ARCH="${2:-}"; shift 2 ;;
        --sysroot)      SYSROOT="${2:-}"; shift 2 ;;
        --fetch-sysroot) FETCH_HOST="${2:-}"; shift 2 ;;
        --jobs)         JOBS="${2:-}"; shift 2 ;;
        --clean)        CLEAN=1; shift ;;
        --package)      DO_PACKAGE=1; shift ;;
        --no-ort)       NO_ORT=1; shift ;;
        --deploy)       DEPLOY_HOST="${2:-}"; shift 2 ;;
        --lua-only)     LUA_ONLY=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "build_arm64: 未知参数 $1" >&2; usage >&2; exit 2 ;;
    esac
done

# --deploy 主机没写 user@ 就补 root@。**这不是洁癖**：ssh/scp 拿**裸 IP** 时不套用
# ~/.ssh/config 里 `Host 125 x96x3 sm1` 那种别名块（那块的 User root 只在写 `125`
# 时才生效），于是退回本机用户名 quqiufeng，目标机上没这账号 → sshd 立刻
# `Connection closed by invalid user quqiufeng [preauth]`，scp 只报一句
# `Connection closed`。看起来像 wifi 断流，实际一条路都没走通（2026-12-10 连踩两次，
# 手动敲 root@ 就秒过，白排查了半天）。别名写法也一并补：显式 root@ 对两种都成立。
if [ -n "$DEPLOY_HOST" ]; then
    case "$DEPLOY_HOST" in
        *@*) ;;
        *) DEPLOY_HOST="${LITE_DEPLOY_USER:-root}@$DEPLOY_HOST" ;;
    esac
fi

# 部署成功后默认清安装包（本机 + 目标机各一份中间产物）。想留包排查/转发给别人
# 就 LITE_KEEP_PACKAGE=1 —— 两端都认这一个开关，不另设参数。
KEEP_PKG="${LITE_KEEP_PACKAGE:-0}"

case "$ARCH" in
    arm64) DIST_ARCH=arm64; TRIPLE=aarch64-linux-gnu; WANT_MACHINE=183 ;;
    armv7) DIST_ARCH=armv7; TRIPLE=arm-linux-gnueabihf; WANT_MACHINE=40 ;;
    *) echo "build_arm64: 只支持 arm64 / armv7（当前 $ARCH）" >&2; exit 2 ;;
esac
BUILD_DIR="$ROOT/build-$ARCH"

# ---------------- 目标机解释器：没有就送源码过去现场编 ----------------
# 交叉包**不带** LuaJIT 解释器（交叉编链的是 build 机的 glibc 符号版本，目标机 glibc
# 更老时 exec 都进不去，见 tools/cross.sh 末尾），于是「装完能跑」还差目标机这一步。
# 人工口诀 apt install luajit 在盒子上经常走不通（源旧/离线/没 key），而源码 make 也就
# 50 秒、1.1MB 源码，比留一个人肉待办便宜，所以 --deploy 顺带把它补上。
# 幂等：PATH 上已经有了就只报版本，不碰 /usr/local。
# 落点是 make install 的默认 PREFIX=/usr/local：bin/luajit(+luajit-2.1.<relver>)、
# share/luajit-2.1/jit/*.lua（require("jit.v") 要用，必须与二进制同批）、include/。
ensure_target_luajit() {
    local host="$1"
    local SSH=(ssh) SCP=(scp)
    if ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" true 2>/dev/null; then
        SSH=(ssh -o BatchMode=yes)   # 免密可用就别弹密码提示，管道里弹必卡死
        SCP=(scp -o BatchMode=yes)
    fi

    if "${SSH[@]}" "$host" 'command -v luajit >/dev/null 2>&1'; then
        echo -n "build_arm64: 目标机已有 luajit → "
        "${SSH[@]}" "$host" 'luajit -v 2>&1 | head -1'
        return 0
    fi

    echo "build_arm64: 目标机没有 luajit → 送源码现场编（约 50s，装到 /usr/local/bin）"

    # 编之前先问清楚「能不能编」，否则会在远端吐一屏 cc: not found。
    local miss
    miss="$("${SSH[@]}" "$host" 'm=""
        command -v make >/dev/null 2>&1 || m="$m make"
        command -v cc >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1 || m="$m cc/gcc"
        command -v tar >/dev/null 2>&1 || m="$m tar"
        printf "%s" "$m"')"
    if [ -n "$miss" ]; then
        echo "build_arm64: [FAIL] 目标机缺构建工具：$miss" >&2
        echo "        装了再重跑：ssh $host 'apt install -y build-essential'（或 apt install -y luajit）" >&2
        exit 1
    fi

    # 非 root 时 /usr/local 要 sudo；-n 不交互，避免密码提示卡在管道里。
    local pre=""
    if [ "$("${SSH[@]}" "$host" 'id -u')" != 0 ]; then
        if "${SSH[@]}" "$host" 'sudo -n true' 2>/dev/null; then
            pre="sudo -n"
        else
            echo "build_arm64: [FAIL] 目标机 $host 不是 root 也不能 sudo -n，装不进 /usr/local/bin" >&2
            echo "        换 root 账号，或先在目标机装好 luajit 再重跑" >&2
            exit 1
        fi
    fi

    # 源码包用 git archive 取「已签入的文件」，不手写 --exclude：
    #   1) 手写排除必然漏——src/host/ 里 buildvm_libbc.h 是**签入的源码**不是生成物，
    #      按目录剪掉会 make 报 `No rule to make target 'host/buildvm_libbc.h'`；
    #   2) 宿主编出来的 .o/.a/host/buildvm 一旦混进去，时间戳比 .c 新，make 认为已编
    #      过，链接出来的东西架构不对，报错还一点都不指向这里。
    # tracked 261 个文件 / 1.19MB，两端都验过（盒子 H618 上编出 e_machine=183、jit.v 可用）。
    local tgz
    tgz="$(mktemp "${TMPDIR:-/tmp}/lite-luajit-src-XXXXXX").tar.gz"
    if ! git -C "$ROOT" archive --format=tar.gz --prefix=luajit/ -o "$tgz" HEAD:third_party/luajit; then
        echo "build_arm64: [FAIL] git archive 取不到 third_party/luajit（$ROOT 不是 git 检出？）" >&2
        rm -f "$tgz"
        exit 1
    fi
    local rdir="/tmp/lite-luajit-src"
    "${SCP[@]}" -q "$tgz" "$host:$rdir.tar.gz"
    rm -f "$tgz"

    "${SSH[@]}" "$host" "set -e
        rm -rf $rdir && mkdir -p $rdir
        tar xzf $rdir.tar.gz -C $rdir
        cd $rdir/luajit
        make -j\$(nproc) >/dev/null
        $pre make install PREFIX=/usr/local >/dev/null
        cd / && rm -rf $rdir $rdir.tar.gz"

    # 验：PATH 上真能取到，且版本信息对得上（解释器自己报的是 LuaJIT 2.1）。
    local got
    got="$("${SSH[@]}" "$host" 'command -v luajit 2>/dev/null || true')"
    if [ -z "$got" ]; then
        echo "build_arm64: [FAIL] 编完了但 PATH 上没有 luajit（/usr/local/bin 不在远端 PATH？）" >&2
        exit 1
    fi
    echo -n "build_arm64: luajit 就位 $got → "
    "${SSH[@]}" "$host" 'luajit -v 2>&1 | head -1'
}

# ---------------- --lua-only：只搬 *.lua ----------------
# 纯 Lua 改动不必重走工具链/sysroot/打包，所以这条分支必须放在下面那堆前置检查
# **之前**就返回：否则「只想送两个插件」还得先备齐 2GB sysroot。
if [ "$LUA_ONLY" = 1 ]; then
    [ -n "$DEPLOY_HOST" ] || {
        echo "build_arm64: --lua-only 要和 --deploy HOST 一起用（它不编译，只送文件）" >&2
        exit 2
    }
    echo "build_arm64: --lua-only → $DEPLOY_HOST（跳过工具链/sysroot/编译/打包）"
    ssh -o BatchMode=yes "$DEPLOY_HOST" true 2>/dev/null || {
        echo "build_arm64: [FAIL] ssh $DEPLOY_HOST 不通（免密/主机密钥先确认）" >&2
        exit 1
    }
    # 安装根从远端 ~/.local/bin/lite 软链反推，不写死 ~/.local/share/lite：
    # 换了 PREFIX 的机器上写死就会往一个空目录里放插件，而 --version 一路正常。
    RAPP="$(ssh -o BatchMode=yes "$DEPLOY_HOST" 'readlink -f "$HOME/.local/bin/lite" 2>/dev/null' || true)"
    case "$RAPP" in
        */tools/lite) RDIR="${RAPP%/tools/lite}" ;;
        *)  echo "build_arm64: [FAIL] 远端没有已装的 lite（$DEPLOY_HOST:~/.local/bin/lite → ${RAPP:-空}）" >&2
            echo "        先跑一次整包：./build_arm64.sh --deploy $DEPLOY_HOST" >&2
            exit 1 ;;
    esac
    echo "build_arm64: 远端安装根 $RDIR"

    # 只挑 *.lua。目标机的 helper/*.so 是那块板子自己 gcc 编的 arm64 二进制，本机
    # 同名文件是 x86 的，整目录同步 = 覆盖成「加载成功、一调用就 nil」；.json 是
    # native 给本地 .so 配的描述，同理不过去。app_*_map.lua 是 uimap 在哪台机器上
    # 学出来的坐标，属于那台机器，不跨机覆盖。
    listf="$(mktemp)"
    trap 'rm -f "$listf"' EXIT
    ( cd "$ROOT" && find lua helper -type f -name '*.lua' ! -name 'app_*_map.lua' | sort ) > "$listf"
    nfiles="$(wc -l < "$listf")"
    [ "$nfiles" -gt 0 ] || { echo "build_arm64: [FAIL] lua/ 和 helper/ 下一个 .lua 都没有" >&2; exit 1; }
    echo "build_arm64: $nfiles 个 .lua（.so/.json 留给目标机）"

    tar -cf - -C "$ROOT" -T "$listf" | ssh -o BatchMode=yes "$DEPLOY_HOST" "tar -xf - -C '$RDIR'"

    # md5 逐个对账：tar 成功只说明字节送到了，不代表落对了路径。
    lmd5="$( cd "$ROOT" && tr '\n' '\0' < "$listf" | xargs -0 md5sum | sort -k2 )"
    rmd5="$( ssh -o BatchMode=yes "$DEPLOY_HOST" "cd '$RDIR' && tr '\n' '\0' | xargs -0 md5sum" < "$listf" | sort -k2 )"
    if [ "$lmd5" = "$rmd5" ]; then
        echo "build_arm64: md5 $nfiles/$nfiles 一致"
    else
        echo "build_arm64: [FAIL] md5 对不上，差异（< 本机 / > 远端）：" >&2
        diff <(printf '%s\n' "$lmd5") <(printf '%s\n' "$rmd5") | awk 'NR<=20' >&2
        exit 1
    fi

    # 顺带补解释器：纯 Lua 部署最轻，但如果目标机连 luajit 都没有，送再多 .lua 也起不来。
    ensure_target_luajit "$DEPLOY_HOST"

    # serve 的工具清单是启动时扫一次并 memo 的：不重启，新插件进了盘也进不了模型。
    # 只在真闲着时重启 —— 派活途中重启会把那一轮打断。
    health="$(ssh -o BatchMode=yes "$DEPLOY_HOST" 'curl -sS -m 3 http://127.0.0.1:8765/health' 2>/dev/null || true)"
    if ! printf '%s' "$health" | grep -q '"live":true'; then
        echo "build_arm64: serve 没在跑（/health 无应答），新工具下次启动即生效"
    elif printf '%s' "$health" | grep -q '"busy":true'; then
        echo "build_arm64: serve 正忙，没重启；闲了自己刷新 schema："
        echo "        ssh $DEPLOY_HOST 'cd $RDIR && ./tools/serve_up.sh restart'"
    else
        echo "build_arm64: serve 空闲 → 重启刷新 schema"
        # 归 systemd 管的机器必须走 systemctl：`serve_up.sh restart` 会 setsid 一个
        # 不归 unit 的看护循环，systemd 随后按 Restart=always 又拉起自己的，两个 loop
        # 抢同一个 mem.lock，输的那个每 5s 往日志刷 "memory is locked by pid N"。
        # 退出码必须留神：这里以前是 `... restart | tail -2`，管道把状态吞了，于是
        # 「端口被一只不是 pidfile 管的旧 serve 占着 → restart 根本没换成新进程」也打
        # 成功。别再用管道接，拿 $?（关掉 set -e 单独判，失败要能让部署以非 0 收场）。
        restart_rc=0
        if ssh -o BatchMode=yes "$DEPLOY_HOST" 'systemctl is-active --quiet lite-serve' 2>/dev/null; then
            ssh -o BatchMode=yes "$DEPLOY_HOST" 'systemctl restart lite-serve' || restart_rc=$?
        else
            set +e
            ssh -o BatchMode=yes "$DEPLOY_HOST" "cd '$RDIR' && ./tools/serve_up.sh restart"
            restart_rc=$?
            set -e
        fi
        echo -n "        /health: "
        ssh -o BatchMode=yes "$DEPLOY_HOST" 'curl -sS -m 5 http://127.0.0.1:8765/health' || echo "（无应答）"
        echo
        if [ "$restart_rc" -ne 0 ]; then
            echo "build_arm64: [FAIL] .lua 已经搬好，但 serve 没换成新进程（退出码 $restart_rc，原因见上）" >&2
            echo "        也就是说新插件/新 schema 还没生效，别当部署成功。手动收拾：" >&2
            echo "        ssh $DEPLOY_HOST 'cd $RDIR && ./tools/serve_up.sh status'" >&2
            echo "        ssh $DEPLOY_HOST 'cd $RDIR && ./tools/serve_up.sh restart'" >&2
            exit 1
        fi
    fi

    echo "build_arm64: 完成（lua-only）。没编任何 C，目标机 .so 原样保留。"
    exit 0
fi

# ---------------- 前置：工具链 ----------------
miss=0
for t in "${TRIPLE}-gcc" "${TRIPLE}-g++" "${TRIPLE}-strip" cmake pkg-config; do
    command -v "$t" >/dev/null 2>&1 || { echo "build_arm64: [FAIL] 缺 $t" >&2; miss=1; }
done
if [ "$miss" = 1 ]; then
    echo "        补齐：sudo apt install gcc-${TRIPLE} g++-${TRIPLE} cmake pkg-config" >&2
    exit 1
fi

# ---------------- 前置：sysroot ----------------
# 判据用 usr/lib/<triple> 目录存在，不用「目录能打开」：空壳目录更像半途而废的 rsync。
if [ ! -d "$SYSROOT/usr/lib/$TRIPLE" ] && [ -z "$FETCH_HOST" ]; then
    echo "build_arm64: [FAIL] sysroot 不可用：$SYSROOT（缺 usr/lib/$TRIPLE）" >&2
    echo "        造一份：./tools/build_arm64.sh --fetch-sysroot root@<盒子>" >&2
    exit 1
fi

if [ -n "$FETCH_HOST" ]; then
    command -v rsync >/dev/null 2>&1 || { echo "build_arm64: [FAIL] 缺 rsync" >&2; exit 1; }
    echo "build_arm64: 从 $FETCH_HOST 拉 sysroot → $SYSROOT（约 2GB，慢）"
    mkdir -p "$SYSROOT/usr" "$SYSROOT/opt"
    # 只拉运行/链接需要的东西：/usr 全量 + litehtml 源码树。不拉 /root /home，
    # 那是目标机的私有数据，进 sysroot 只会被误打进包里。
    rsync -a --delete "$FETCH_HOST:/usr/" "$SYSROOT/usr/"
    rsync -a "$FETCH_HOST:/opt/litehtml/" "$SYSROOT/opt/litehtml/" 2>/dev/null || \
        echo "build_arm64: [WARN] 目标机没有 /opt/litehtml，lite_html 会编不过" >&2
    # rsync 保不住绝对软链：目标机的 include -> /opt/litehtml/src/include 在 sysroot 里
    # 指向的是宿主路径（不存在的 x86 树），必须重指成相对路径，否则交叉编找不到 html.h。
    if [ -d "$SYSROOT/opt/litehtml/src/include" ]; then
        ln -sfn src/include "$SYSROOT/opt/litehtml/include"
    fi
    if [ ! -d "$SYSROOT/usr/lib/$TRIPLE" ]; then
        echo "build_arm64: [FAIL] 拉完仍缺 usr/lib/$TRIPLE，检查 $FETCH_HOST 是不是 $ARCH" >&2
        exit 1
    fi
fi

SYSROOT="$(cd "$SYSROOT" && pwd)"

# ---------------- 编（重活在 cross.sh） ----------------
cross_args=(--arch "$ARCH" --build-dir "$BUILD_DIR" --sysroot "$SYSROOT" --jobs "$JOBS")
[ "$CLEAN" = 1 ] && cross_args+=(--clean)
"$ROOT/tools/cross.sh" "${cross_args[@]}"

# ---------------- 出口：清点产物 ----------------
echo "build_arm64: 产物清点（e_machine 必须 = $WANT_MACHINE）"
n_so=0
for so in "$BUILD_DIR"/liblite_*.so "$BUILD_DIR"/*/liblite_*.so; do
    [ -f "$so" ] || continue
    printf '  %-40s %8s  e_machine=%s\n' "${so#"$BUILD_DIR"/}" \
        "$(du -h "$so" | cut -f1)" \
        "$(od -An -tu1 -j18 -N2 "$so" | awk '{print $1}')"
    n_so=$((n_so + 1))
done
[ "$n_so" -gt 0 ] || { echo "build_arm64: [FAIL] 没有产物" >&2; exit 1; }
echo "build_arm64: $n_so 个 .so → $BUILD_DIR"

# ---------------- 可选尾巴：打包 / 部署 ----------------
PKG="$ROOT/dist/lite-linux-$DIST_ARCH.tar.gz"
if [ "$DO_PACKAGE" = 1 ] || [ -n "$DEPLOY_HOST" ]; then
    # ORT 随包与否是「自足 vs 瘦包」的选择，不是安全默认值：
    # asrd/ttsd/ocrd 三个守护全都 NEEDED libonnxruntime.so，安装又是 rm -rf 重铺
    # <app>（手工摆在 <app>/lib 的那份会被删干净，2026-11-29 实测装完全起不来）。
    # 所以只要 sysroot 里有，默认就带上；要瘦包显式 --no-ort。
    DIST_ORT=0
    if [ "$NO_ORT" = 0 ] && ls "$SYSROOT"/opt/voice/lib/libonnxruntime.so* >/dev/null 2>&1; then
        DIST_ORT=1
    fi
    echo "build_arm64: 打包（BUILD_DIR=$BUILD_DIR DIST_ARCH=$DIST_ARCH ort=$DIST_ORT）"
    LITE_BUILD_DIR="$BUILD_DIR" LITE_DIST_ARCH="$DIST_ARCH" \
    LITE_SYSROOT="$SYSROOT" LITE_DIST_WITH_ORT="$DIST_ORT" \
    "$ROOT/tools/package.sh"
    echo "build_arm64: 包 → $PKG（$(du -h "$PKG" | cut -f1)）"
fi

if [ -n "$DEPLOY_HOST" ]; then
    echo "build_arm64: 部署到 $DEPLOY_HOST（覆盖安装，会重启才生效）"
    scp -q "$PKG" "$DEPLOY_HOST:/root/" 
    # 解释器先补：包里没有（glibc 符号版本，见 tools/cross.sh 末尾），目标机没有就送
    # 源码现场编。放在 install 之前是因为 install 尾巴那句 `lite --version` 就要靠它——
    # 缺 luajit 时 lite-lua 直接 exec 失败，set -e 会把这行的报错当成部署失败。
    ensure_target_luajit "$DEPLOY_HOST"
    ssh "$DEPLOY_HOST" "set -e; cd /root
        rm -rf lite-linux-$DIST_ARCH
        tar xzf lite-linux-$DIST_ARCH.tar.gz
        ./lite-linux-$DIST_ARCH/tools/install.sh | grep -E 'installed:|units:'
        ~/.local/bin/lite --version
        # 装完就删远端那两份中间产物（tar + 解开的树，合计约 85M）：盒子空间不是无限
        # 的，每条 --deploy 都囤一份，几个月后 /root 全是旧包。
        # 安全性前提：install.sh 是 cp -rL 拷进 ~/.local/share/lite，装完与解包目录
        # 无关；唯一例外是 LITE_INSTALL_LINK_LUA=1 会把 lua/ 做成软链指回解包目录，
        # 那种情况删了等于把已装好的 lite 弄废 —— 所以先认软链，认出来就留着并报出来。
        if [ '$KEEP_PKG' = 1 ]; then
            echo 'remote: 保留安装包（LITE_KEEP_PACKAGE=1）'
        else
            rkeep=0
            for d in \"\$HOME/.local/share/lite/lua\" \"\$HOME/.local/share/lite/charts\"; do
                [ -L \"\$d\" ] || continue
                case \"\$(readlink -f \"\$d\")\" in
                    /root/lite-linux-$DIST_ARCH/*)
                        echo \"remote: [WARN] \$d 软链指向解包目录，跳过清理（删了已装 lua 就没了）\"
                        rkeep=1 ;;
                esac
            done
            if [ \"\$rkeep\" = 0 ]; then
                rm -rf /root/lite-linux-$DIST_ARCH.tar.gz /root/lite-linux-$DIST_ARCH
                echo 'remote: 已清理安装包（约 85M）'
            fi
        fi"
    # ---- 本机侧清包 ----
    # 只在 --deploy 成功走到这里才删：set -e 保证 scp/install/--version 全过；
    # 部署失败脚本早退，包还在，正好用来排查。不带 --deploy 的 --package 一律不动
    # （那种包是给人手动拷的，删了等于白编一次）。
    if [ "$KEEP_PKG" = 1 ]; then
        echo "build_arm64: 保留本机安装包（LITE_KEEP_PACKAGE=1）"
    else
        freed=0
        # du -m 对目录是**每个子目录一行**，多行数字塞进 $(( )) 会算术语法错，
        # 而 set -e 让错误行后的 rm 再也执行不到（实测：远端清了、本机 64M 树还在）。
        # 所以一律 du -sm 取单行总计，且非数字（空/怪 locale）按 0 处理。
        _mb() {
            local n
            n="$(du -sm "${1:?}" 2>/dev/null | cut -f1 | tr -cd '0-9')"
            echo "${n:-0}"   # 空/怪 locale 兜 0：$((x + )) 是语法错，会带崩后面的 rm
        }
        if [ -f "$PKG" ]; then
            freed=$((freed + $(_mb "$PKG")))
            rm -f "$PKG"
        fi
        # 解开的树用与 $PKG 同一套命名（本脚本不 source tools/_arch.sh，
        # 所以别借 LITE_DIST_NAME，那个变量这里是空的）。
        pkgdir="$ROOT/dist/lite-linux-$DIST_ARCH"
        if [ -d "$pkgdir" ]; then
            freed=$((freed + $(_mb "$pkgdir")))
            rm -rf "${pkgdir:?}"
        fi
        [ "$freed" -gt 0 ] && echo "build_arm64: 已清理本机安装包（约 ${freed}M）"
        PKG=""   # 下面汇总别再把已删的路径报出来
    fi
fi

echo "build_arm64: 完成。"
echo "  .so       $BUILD_DIR"
echo "  sysroot   $SYSROOT"
if [ -f "$PKG" ]; then echo "  包        $PKG（$(du -h "$PKG" | cut -f1)）"; fi
if [ -n "$DEPLOY_HOST" ] && [ "$KEEP_PKG" != 1 ]; then
    echo "  包        （已清理；要留包下次加 LITE_KEEP_PACKAGE=1）"
fi
exit 0
