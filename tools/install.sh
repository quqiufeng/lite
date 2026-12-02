#!/usr/bin/env bash
# 安装：<prefix>/share/lite + <prefix>/bin/lite。
#
# 原则：装进去的必须由当前源码树现打，绝不复用旧 dist。
# 旧实现是「dist 存在就直接 cp」，改了 lua 却装上几天前的包，
# 现象是改的代码"不生效"，排查极浪费时间。package 只要 0.6s，不值得省。
# 唯一例外：解包安装（树里没有 src/，本来就是别人打好的产物），见 PREBUILT。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/tools/_arch.sh"
DIST="$ROOT/dist/$LITE_DIST_NAME"
APP="${PREFIX:-$HOME/.local}/share/lite"
BIN="${PREFIX:-$HOME/.local}/bin"

# 判「这棵树是不是已经打好的包」：没有 src/（release tarball 不含 C 源码），
# 且 dist/ 或树根上已经有 tools/lite。tar 根目录就是 lite-linux-arm64/ 本身，
# 里面没有 dist/ 子目录，所以两个位置都要看。
PREBUILT=0
if [ ! -d "$ROOT/src" ] && { [ -x "$DIST/tools/lite" ] || [ -x "$ROOT/tools/lite" ]; }; then
    PREBUILT=1
fi

if [ "${LITE_SKIP_PACKAGE:-0}" = "1" ] || [ "$PREBUILT" = "1" ]; then
    # 逃生阀：release.sh 刚打完包，或明确知道自己要复用现成产物时用。
    #
    # 解包安装（release tarball）也走这条路：包里的树没有 src/ 和 CMakeLists.txt，
    # 在这儿重跑 package.sh 只会把**已经打好的产物再打包一次**，而它的输入
    # （build/*.so 之外的 lib/liblite_*.so、$LITE_SYSROOT 里的 liblitehtml/gumbo）
    # 在目标机上根本不存在 —— 实测在 123 上装完 lib/ 全空、build/ 只剩 2 个 .so，
    # html→png 与 tui/capture 一起失联。包是别人打好的，就照用。
    # 优先树根：$DIST 是 <root>/dist/<name>，只在「源码树刚被 release.sh 打好包、
    # 想复用那份产物」时才该选。反过来先选 $DIST 会中一个隐蔽的陷阱——目标机上
    # 若残留一个 <root>/dist/<name>（早先 LITE_SKIP_PACKAGE 手工摆的、或有人解包
    # 到 dist 下），它的 tools/lite 也是可执行的，于是整个安装源切到那份残树：
    # 装完 lib/ 全空、build/ 只剩 cache+html，tui/capture/image 与 html→png 一起
    # 失联，而 install.sh 一路不报错（2026-11-28 在 123 上实测踩到）。
    # 显式指定源树优先：release.sh 刚打完包，要装的就是那份**打包结果**，不是源码树。
    # 从源码树装会同时错两头 —— build/ 里是调试残留（CMakeCache/dbg_*/verify*）而且
    # 只有 liblite_html.so，package.sh 从 $LITEHTML_PREFIX 收进来的 liblitehtml.so.0 /
    # libgumbo.so.0 永远到不了安装树；lib/ 那边反过来几乎是空的，dist/lib 里的
    # jpeg/webp/png/ocr 全漏。release.sh 末尾那条每次必现的 WARN 就是这么来的。
    if [ -n "${LITE_INSTALL_SRC:-}" ]; then
        SRC="$LITE_INSTALL_SRC"
        [ -x "$SRC/tools/lite" ] || {
            echo "install: LITE_INSTALL_SRC=$SRC 不是可用的安装树（缺 tools/lite）" >&2
            exit 1
        }
    else
        SRC="$ROOT"
        [ -x "$SRC/tools/lite" ] || SRC="$DIST"
        [ -x "$SRC/tools/lite" ] || {
            echo "install: skip-package 但既没有 $DIST 也没有 $ROOT/tools/lite" >&2
            exit 1
        }
    fi
    echo "install: reusing existing tree ($SRC)"
else
    # 原生库若比 C 源码旧，先重建；否则 dist 里的 .so 仍是老二进制。
    if [ -f "$ROOT/CMakeLists.txt" ] && [ -d "$ROOT/src" ]; then
        newest="$(ls -t "$ROOT"/build/*.so 2>/dev/null | head -1 || true)"
        if [ -z "$newest" ] || [ -n "$(find "$ROOT/src" "$ROOT/CMakeLists.txt" \
                -newer "$newest" -print -quit 2>/dev/null)" ]; then
            echo "install: C sources newer than build/*.so -> rebuilding"
            "$ROOT/tools/build.sh"
        fi
    fi
    "$ROOT/tools/package.sh"
    SRC="$DIST"
fi

# $APP 既是安装目录，也是数据目录（sessions/ 会话镜像、codesearch/ 索引、老版本
# memdb/、wx-watch/ 微信守护的 state+日志）。直接 rm -rf 会连用户数据一起删：跑一次
# release 就丢全部 codesearch 索引和会话备份（2026-11-13 实测，dfproj 索引 +
# sessions/*.jsonl 一次 rm 全没）。
# 所以先把数据目录挪到临时区，装完再挪回来；KEEP 只列**数据**，装进去的东西照旧全删。
# 加新目录的判据：它是进程运行期自己写的、删了不可再生（wx-watch 丢了等于派发历史清零，
# same_after 去重和 last 指纹一起失忆）。dist 里同名目录属于程序本体，不在这个列表。
KEEP="sessions codesearch memdb wx-watch"
STASH="$(mktemp -d)"
for d in $KEEP; do
    [ -e "$APP/$d" ] && mv "$APP/$d" "$STASH/$d"
done
rm -rf "$APP"
mkdir -p "$APP" "$BIN"
cp -rL "$SRC/." "$APP/"
for d in $KEEP; do
    [ -e "$STASH/$d" ] && mv "$STASH/$d" "$APP/$d"
done
rmdir "$STASH"
# 源码树安装时默认把 lua/ 做成软链：改 Lua 后重启即生效，不再出现
# “源码改了但 /usr/local 还是旧副本”。dist 独立部署仍保持实体拷贝。
if [ "${LITE_INSTALL_LINK_LUA:-0}" = "1" ] && [ "$ROOT" != "$APP" ] && [ -d "$ROOT/lua" ]; then
    rm -rf "$APP/lua"
    ln -s "$ROOT/lua" "$APP/lua"
    echo "install: lua -> $ROOT/lua (symlink)"
fi
chmod +x "$APP/tools/lite" "$APP/tools/lite-lua" "$APP/tools/run.sh"

ln -sf "$APP/tools/lite" "$BIN/lite"
ln -sf "$APP/tools/lite-lua" "$BIN/lite-lua"

# 全局解释器（可选）：LITE_INSTALL_LUAJIT=1|global 把包里那份 luajit 装成系统级的
# /usr/local/bin/luajit（LITE_LUAJIT_PREFIX 可改前缀）。默认不碰 /usr/local —— 那是
# 别人的地盘，而且 x86 包里的二进制在 arm 上根本跑不动。
# 布局与 `make install PREFIX=/usr/local` 对齐，三样东西成套：
#   bin/luajit -> luajit-2.1.<relver>   解释器（静态链 libluajit，无需 LD_LIBRARY_PATH）
#   share/luajit-2.1/jit/*.lua          require("jit.v"|"jit.vmdef") 要用；与二进制**必须
#                                       同批**，混进系统旧 share 会 "LuaJIT core/library
#                                       version mismatch"（实测，tools/lite-lua 也为此把包内
#                                       路径排在 LUA_PATH 最前）
#   include/luajit-2.1/*.h              C API：gcc -I/usr/local/include -lluajit-5.1
# 架构先按 ELF e_machine 验一遍：不对就跳过而不是 exec（exec format error 一堆噪声）。
if [ "${LITE_INSTALL_LUAJIT:-0}" = "1" ] || [ "${LITE_INSTALL_LUAJIT:-0}" = "global" ]; then
    _lj="$APP/third_party/luajit/src/luajit"
    _ljdir="$APP/third_party/luajit"
    _p="${LITE_LUAJIT_PREFIX:-/usr/local}"
    _m=""
    [ -f "$_lj" ] && _m="$(od -An -tu1 -j18 -N2 "$_lj" | awk '{print $1}')"
    case "$(uname -m)" in
        aarch64|arm64) _want=183 ;;
        x86_64|amd64)  _want=62 ;;
        *)             _want="" ;;
    esac
    if [ ! -f "$_lj" ]; then
        echo "luajit:     包里没有解释器（third_party/luajit/src/luajit 缺失）→ 跳过全局安装"
        echo "            要它进包：tools/cross.sh --luajit（交叉）或本机 make（原生）"
    elif [ -n "$_want" ] && [ "$_m" != "$_want" ]; then
        echo "luajit:     包内 e_machine=${_m:-?}、本机 $(uname -m) → 跳过全局安装"
    elif ! mkdir -p "$_p/bin" 2>/dev/null || [ ! -w "$_p/bin" ]; then
        echo "luajit:     $_p/bin 不可写（要 root）→ 跳过全局安装"
    else
        _rel="$(cat "$_ljdir/.relver" 2>/dev/null || true)"
        if [ -n "$_rel" ]; then _name="luajit-2.1.$_rel"; else _name="luajit"; fi
        _prev="$(readlink "$_p/bin/luajit" 2>/dev/null || true)"
        install -m 0755 "$_lj" "$_p/bin/$_name"
        ln -sf "$_name" "$_p/bin/luajit"
        [ -n "$_prev" ] && [ "$_prev" != "$_name" ] &&
            echo "luajit:     原 $_p/bin/luajit -> $_prev 已被替换（旧目标本身没动）"
        if [ -d "$_ljdir/src/jit" ]; then
            install -d "$_p/share/luajit-2.1/jit"
            install -m 0644 "$_ljdir"/src/jit/*.lua "$_p/share/luajit-2.1/jit/"
        fi
        if [ -d "$_ljdir/src" ]; then
            install -d "$_p/include/luajit-2.1"
            install -m 0644 "$_ljdir"/src/*.h "$_p/include/luajit-2.1/" 2>/dev/null || true
            install -m 0644 "$_ljdir"/src/lua.hpp "$_p/include/luajit-2.1/" 2>/dev/null || true
        fi
        echo "luajit:     $_p/bin/luajit -> $_name ($("$_p/bin/luajit" -v 2>/dev/null | head -1))"
        # 共享库（C API / 被 embed 时用）：命名与 `make install` 一致，
        # 目标机装过系统 luajit 也走 /usr/local/lib 优先，ldconfig 才认。
        _ljs="$(ls "$_ljdir"/src/libluajit.so 2>/dev/null || true)"
        if [ -n "$_ljs" ] && [ -n "$_rel" ]; then
            install -d "$_p/lib"
            install -m 0755 "$_ljs" "$_p/lib/libluajit-5.1.so.2.1.$_rel"
            ln -sf "libluajit-5.1.so.2.1.$_rel" "$_p/lib/libluajit-5.1.so.2"
            ln -sf "libluajit-5.1.so.2.1.$_rel" "$_p/lib/libluajit-5.1.so"
            command -v ldconfig >/dev/null 2>&1 && ldconfig 2>/dev/null || true
            echo "luajit:     $_p/lib/libluajit-5.1.so.2.1.$_rel（-I$_p/include/luajit-2.1 -lluajit-5.1）"
        fi
    fi
fi

echo "installed: $BIN/lite"
echo "config:    ~/.config/lite/config.lua (not touched)"
echo "note:      已在运行的 lite 仍用旧代码，需退出重启才生效"
# 常驻守护（asrd/ttsd/ocrd）的 unit **不进包也绝不自动改 /etc/systemd/system**
# （§18：改了要人确认）。但漏掉这一步的后果是「装了 lite、语音/OCR 却永远不可用」，
# 且 status 一句话看不出来——装完顺手把话讲到，别让人自己想起来。
if [ -d "$APP/helper/units" ] && ls "$APP/helper/units"/*.service >/dev/null 2>&1; then
    echo "units:     语音/OCR 守护需手动装（不装 = asrd/ttsd/ocrd 不会自启）："
    echo "             sudo cp $APP/helper/units/*.service /etc/systemd/system/"
    echo "             sudo systemctl daemon-reload && sudo systemctl enable --now asrd ttsd ocrd"
fi
