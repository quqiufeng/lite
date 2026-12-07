#!/usr/bin/env bash
# 生成 dist/lite-linux-<arch>.tar.gz（LuaJIT + cjson + lua + tools）。
# 架构后缀见 tools/_arch.sh：x86_64 -> x64，aarch64 -> arm64，可用 LITE_DIST_ARCH 覆盖。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/tools/_arch.sh"
DIST="$ROOT/dist/$LITE_DIST_NAME"

# ---------------- 产物目录与「包给谁」 ----------------
# BUILD_DIR 可覆盖：交叉编译（tools/cross.sh）把产物写进 build-arm64/，本机 build/
# 留给宿主自己的 lite —— 两份并存，互不覆盖。
BUILD_DIR="${LITE_BUILD_DIR:-$ROOT/build}"

_elf_machine() { od -An -tu1 -j18 -N2 "$1" 2>/dev/null | awk '{print $1}'; }
_target_machine() {
    case "$LITE_DIST_ARCH" in
        arm64) echo 183 ;;
        armv7|armv6) echo 40 ;;
        x86) echo 3 ;;
        *) echo 62 ;;
    esac
}
case "$(uname -m)" in
    x86_64|amd64)  HOST_MACHINE=62 ;;
    aarch64|arm64) HOST_MACHINE=183 ;;
    armv7l|armv6l) HOST_MACHINE=40 ;;
    i386|i686)     HOST_MACHINE=3 ;;
    *)             HOST_MACHINE=0 ;;
esac
WANT_MACHINE="$(_target_machine)"
CROSS_PKG=0
[ "$WANT_MACHINE" = "$HOST_MACHINE" ] || CROSS_PKG=1

# 一个 .so 的直接依赖 → "<soname>\t<实路径>"（解析不出时路径为空）。
# 同架构照旧用 ldd：它真的把库 load 起来，最准。
# 跨架构不能用 ldd —— ldd 是个「跑起来看」的脚本，foreign .so 它会直接说
# not a dynamic executable，依赖于是空着，随包的 liblitehtml/libgumbo 全漏，
# 到目标机上才炸 html→png。交叉时静态读 DT_NEEDED，再在 sysroot 里按名解析。
_sysroot_find() {
    local name="$1" d
    [ -n "${LITE_SYSROOT:-}" ] || return 0
    for d in "$LITE_SYSROOT/usr/lib/aarch64-linux-gnu" "$LITE_SYSROOT/lib/aarch64-linux-gnu" \
             "$LITE_SYSROOT/opt/litehtml/build-pic/src/gumbo" "$LITE_SYSROOT/opt/litehtml/build-pic" \
             "$LITE_SYSROOT/usr/lib"; do
        [ -e "$d/$name" ] && { realpath "$d/$name"; return 0; }
    done
    return 0
}
_needed_of() {
    local so="$1"
    if [ "$CROSS_PKG" = 0 ]; then
        ldd "$so" 2>/dev/null | awk '$2=="=>" {print $1"\t"$3}'
        return 0
    fi
    # readelf 输出跟着 locale 变（中文 "共享库：[libc.so.6]"），所以别按字段号取，
    # 直接抓行内第一对方括号 —— 早先 `$5` 在 zh_CN 下取到的是 "共享库：[…]" 整段，
    # 一头都没匹配上，随包的 liblitehtml/libgumbo 就这么静默漏掉了。
    LC_ALL=C readelf -d "$so" 2>/dev/null \
        | awk '/NEEDED/ { if (match($0, /\[[^]]*\]/)) print substr($0, RSTART+1, RLENGTH-2) }' \
        | while read -r n; do printf '%s\t%s\n' "$n" "$(_sysroot_find "$n")"; done
}


rm -rf "$DIST"
mkdir -p "$DIST/lua" "$DIST/tools" "$DIST/third_party" "$DIST/build" "$DIST/lib" \
         "$DIST/bin" "$DIST/helper" "$DIST/models"

cp -r "$ROOT/lua/." "$DIST/lua/"
if [ -d "$ROOT/helper" ]; then
    # 必须递归：helper/lib/*.lua 是插件共用的库（webdav/music/uimap/usb/adb/md4c…），
    # helper/assets/ 是字体与 CSS（md2png/trending 出图用）。早期这里只拷
    # `-maxdepth 1 -type f`，安装版于是缺整个 lib/ 与 assets/，插件在目标机上
    # 一 require 就炸（music 报 "cannot load webdav lib …"）。整目录 `cp -r` 一次到位。
    find "$ROOT/helper" -mindepth 1 -maxdepth 1 ! -name '.gitkeep' \
        -exec cp -r {} "$DIST/helper/" \;
fi

# helper/*.so 是 native 工具编出来的，每次 build 都留一份 <name>-<ts>[-<n>].so，
# 只有 <name>.json 清单里点名的那份是活的（_helper_so_abs 就按它找，见
# lua/core/tools.lua）。上面是无脑 `cp -r`，历次构建的旧副本会一起进包 ——
# 白涨体积，也让「装的到底是哪一版」没法一眼看出来。这里按清单剪一遍。
prune_stale_helper_so() {
    local dir="$1" f base stem name dropped=0 kept=0
    [ -d "$dir" ] || return 0
    for f in "$dir"/*.so; do
        [ -e "$f" ] || continue
        base="$(basename "$f")"
        stem="${base%.so}"
        case "$stem" in
            *-[0-9]*) ;;                    # 只认带时间戳的历史副本
            *) continue ;;                  # 裸 <name>.so 是清单缺失时的兜底候选，留着
        esac
        name="${stem%%-[0-9]*}"
        if [ -f "$dir/$name.json" ] && grep -qF "\"$base\"" "$dir/$name.json"; then
            kept=$((kept + 1))
        else
            rm -f "$f"
            dropped=$((dropped + 1))
        fi
    done
    if [ "$dropped" -gt 0 ]; then
        echo "package: helper/ 剪掉 $dropped 个清单未点名的旧 .so（保留 $kept 个）"
    fi
}
# 交叉编好的 helper C 插件（cross.sh 落地 $BUILD_DIR/helper/）：先收进 DIST/helper，
# 再走下面的 prune_stale 与 prune_foreign —— 两个 prune 都按「清单点名 / e_machine」
# 判，arm64 的那份会留下、宿主的才剪。顺序必须在这两个 prune 之前，否则包里只剩 .c。
if [ "$CROSS_PKG" = 1 ] && [ -d "$BUILD_DIR/helper" ]; then
    cp -f "$BUILD_DIR"/helper/* "$DIST/helper/" 2>/dev/null || true
    echo "package: 收进 $BUILD_DIR/helper 的交叉 C 插件"
fi
prune_stale_helper_so "$DIST/helper"

# 交叉打包：helper/*.so 是 native 在**宿主**上编的，e_machine 与目标不符。
# 打进包里目标机 ffi.load 会失败（plugins 报 load error），而 Lua 插件本身
# 必须留着（真跨平台），所以只剪 .so 和它的 .json 清单，别的不动。
prune_foreign_helper_so() {
    local dir="$1" f base m n=0
    # 目录里还有没有**目标架构**的同名 .so？还有就别删清单 —— 上面刚把 cross.sh
    # 出的 arm64 副本收进来，而这里遍历到的是同一个 <name> 的 x86 旧副本，无脑删
    # json 会把活的那份的清单也带走（包能解开、插件却报 helper not found）。
    has_good_so() {
        local g
        for g in "$dir/$1"-[0-9]*.so; do
            [ -e "$g" ] || continue
            [ "$(_elf_machine "$g" || true)" = "$WANT_MACHINE" ] && return 0
        done
        return 1
    }
    [ -d "$dir" ] || return 0
    # 必须连 *.so.<ver> 一起扫：libonnxruntime.so.1（25MB，宿主 x86）不长成 *.so，
    # 只扫 *.so 会让它活下来，包体瞬间胖 25MB 且目标机加载必炸。
    for f in "$dir"/*.so "$dir"/*.so.*; do
        [ -e "$f" ] || continue
        m="$(_elf_machine "$f" || true)"
        [ "$m" = "$WANT_MACHINE" ] && continue
        base="$(basename "$f")"
        rm -f "$f"
        n=$((n + 1))
        # 清单点名这份 .so 的插件一并退化成「只有 lua 逻辑」，别留悬空引用。
        # 只有插件那份 <name>-<ts>.so 配 json；lib*.so.<ver> 这种没有。
        case "$base" in
            *.so)
                local stem_name
                stem_name="$(basename "${base%.so}" | sed 's/-[0-9].*$//')"
                has_good_so "$stem_name" || rm -f "$dir/$stem_name.json"
                ;;
        esac
    done
    [ "$n" -gt 0 ] && echo "package: ${dir#$DIST/}/ 剪掉 $n 个非目标架构 .so（e_machine≠$WANT_MACHINE）"
    return 0
}
[ "$CROSS_PKG" = 1 ] && prune_foreign_helper_so "$DIST/helper"

cp "$ROOT/AGENTS.md" "$ROOT/design.md" "$ROOT/trace.md" "$DIST/"
if [ -f "$BUILD_DIR/liblite_cache.so" ]; then
    cp "$BUILD_DIR/liblite_cache.so" "$DIST/build/"
fi
if [ -f "$BUILD_DIR/liblite_codesearch.so" ]; then
    cp "$BUILD_DIR/liblite_codesearch.so" "$DIST/build/"
fi

if [ -f "$BUILD_DIR/liblite_capture.so" ]; then
    cp "$BUILD_DIR/liblite_capture.so" "$DIST/lib/"
fi
if [ -f "$BUILD_DIR/liblite_tui.so" ]; then
    cp "$BUILD_DIR/liblite_tui.so" "$DIST/lib/"
fi

# 随包的 ocr 库：只收「仓库内实体文件」。
# 任何指向仓库外的软链（典型：CUDA provider 329MB 接的是系统
# onnxruntime-gpu）都不打包 —— 下面的 `tar -h` 会解引用软链，把系统库
# 实体塞进 tarball。目标机需要 GPU 时用 tools/cuda_provider.sh link 自己接。
#
# 判断依据是 realpath 是否在 $ROOT 内，而不是文件名：这样以后接任何大块
# 系统库（TRT provider、cudnn…）都自动不会进包，不用逐条加黑名单。
EXTERNAL_LIBS=()
if [ -d "$ROOT/third_party/ocr/lib" ]; then
    for src in "$ROOT/third_party/ocr/lib/"*.so*; do
        [ -e "$src" ] || continue
        bn="$(basename "$src")"
        case "$bn" in
            *providers_cuda*) continue ;;   # 双保险：即便有人放成实体文件也不收
            # onnxruntime 核心库 25MB，占整个包一半。目标机一般已装
            # （onnxruntime-gpu 的 pip 包 / 系统包），用 tools/ort_link.sh 接。
            # 确实要随包分发时设 LITE_DIST_WITH_ORT=1。
            libonnxruntime.so.1)
                [ "${LITE_DIST_WITH_ORT:-0}" = "1" ] || { SKIP_ORT=1; continue; }
                ;;
        esac
        real="$(readlink -f "$src" 2>/dev/null || echo "$src")"
        case "$real" in
            "$ROOT"/*) ;;
            *)
                EXTERNAL_LIBS+=("$bn -> $real")
                continue
                ;;
        esac
        # 直接拷实体（libocr_simple 76KB）。不能用相对软链：
        # "../../../third_party/ocr/lib/xxx" 从 dist/lite-linux-<arch>/lib 往上
        # 三级正好回到源码树根，链会解析到 $ROOT 而不是 dist 内部 ——
        # 单拷 dist 出去就断链，install.sh 的 `cp -rL` 也依赖源树在。
        cp -f "$real" "$DIST/lib/$bn"
    done
fi
# 记下目标机需要哪个 ORT 版本，供 tools/ort_link.sh 精确匹配
ORT_VER=""
if [ -f "$ROOT/third_party/ocr/lib/libonnxruntime.so.1" ]; then
    ORT_VER="$(strings "$ROOT/third_party/ocr/lib/libonnxruntime.so.1" 2>/dev/null \
        | grep -oE '^1\.[0-9]+\.[0-9]+$' | sort -u | tail -1)"
fi
if [ -n "$ORT_VER" ]; then
    printf '%s\n' "$ORT_VER" >"$DIST/lib/ORT_VERSION"
fi
if [ "${SKIP_ORT:-0}" = "1" ]; then
    echo "package: 跳过 libonnxruntime.so.1（25MB，宿主机提供）"
    echo "         目标机执行 ./tools/ort_link.sh link 接入系统 onnxruntime"
    echo "         要随包分发则 LITE_DIST_WITH_ORT=1 ./tools/package.sh"
fi
if [ "${#EXTERNAL_LIBS[@]}" -gt 0 ]; then
    echo "package: 跳过仓库外的系统库（用 tools/cuda_provider.sh 在目标机按需接入）:"
    for i in "${EXTERNAL_LIBS[@]}"; do echo "  - $i"; done
fi
# lib/ 里的 libocr_simple.so / libonnxruntime_providers_shared.so 是 OCR 侧随仓库
# 存的宿主二进制，交叉包里它们加载必炸（ffi.load: invalid ELF header）。OCR 本就是
# 可选能力（默认连 ORT 都不带），非目标架构的直接剪掉。
[ "$CROSS_PKG" = 1 ] && prune_foreign_helper_so "$DIST/lib"

# ---------------- 语音 / OCR 常驻二进制（dist/bin） ----------------
# helper/{asrsrc,ttssrc,ocrsrc} 是 asrd / asrctl / lite-rms / ttsd / ocrd 与
# libocr_simple.so 的**源码**。它们不是进程内插件（那些走 `native build` 落
# helper/*.so），而是 systemd 拉起的独立守护，装到 <app>/bin 后由
# helper/{asr,tts}.lua 与 helper/units/*.service 按名调用。
#
# 早先这里根本不建 bin/：源码迁进来了、安装版一个二进制都没有，只能回旧装目录拷
# —— 那不叫发布。这里就地用（交叉）工具链编；运行库缺了就明确报错，不静默产出
# 「看起来有语音、装完什么都没有」的包。
#
# 位置必须在 prune_foreign_helper_so "$DIST/lib" **之后**：上面 third_party/ocr/lib
# 那段会拿宿主 x86 的 libocr_simple.so 覆盖同名文件，再被 prune 剪掉；先编后拷就白编。
#
# 运行库来源：sherpa-onnx C API + onnxruntime（aarch64）。第三方预编译二进制，不进
# git（.gitignore 挡 *.so）。交叉打包时放 $LITE_SYSROOT/opt/voice/lib，或 LITE_VOICE_LIB=<dir>。
VOICE_LIB_DIR="${LITE_VOICE_LIB:-${LITE_SYSROOT:+$LITE_SYSROOT/opt/voice/lib}}"
VOICE_ORT_INC="${LITE_ORT_INC:-${LITE_SYSROOT:+$LITE_SYSROOT/usr/include/onnxruntime}}"
_voice_cc() {
    case "$WANT_MACHINE" in
        183) echo aarch64-linux-gnu-gcc ;;
        40)  echo arm-linux-gnueabihf-gcc ;;
        3)   echo i686-linux-gnu-gcc ;;
        *)   echo cc ;;
    esac
}
if [ -f "$ROOT/helper/asrsrc/asrd.c" ] && [ -f "$ROOT/helper/ocrsrc/ocrd.c" ]; then
    _vcc="$(_voice_cc)"
    if ! command -v "$_vcc" >/dev/null 2>&1; then
        echo "package: [WARN] 没有 $_vcc，跳过语音/OCR 二进制（dist 里不会有 bin/）" >&2
        echo "         装工具链：sudo apt install gcc-aarch64-linux-gnu" >&2
    else
        _vlibs=""
        if [ -n "$VOICE_LIB_DIR" ] && ls "$VOICE_LIB_DIR"/libsherpa-onnx-c-api.so >/dev/null 2>&1 \
           && ls "$VOICE_LIB_DIR"/libonnxruntime.so* >/dev/null 2>&1; then
            _vlibs=1
        fi
        _vtargets="asrctl lite-rms"
        if [ -n "$_vlibs" ]; then
            _vtargets="$_vtargets asrd ttsd"
            [ -d "$VOICE_ORT_INC" ] && _vtargets="$_vtargets ocrd libocr_simple"
        else
            echo "package: [WARN] 缺 sherpa-onnx/onnxruntime 运行库（找的是 ${VOICE_LIB_DIR:-<未设>}）" >&2
            echo "         只编 asrctl/lite-rms，asrd/ttsd/ocrd 不进包；要全编就：" >&2
            echo "         LITE_VOICE_LIB=/path/to/lib LITE_ORT_INC=/path/to/onnxruntime/include ./tools/package.sh" >&2
            # 本机打包常见坑（详见 README「本机（x86_64）打全包」）：sherpa 与 ORT 必须同源。
            # /opt/sherpa-onnx/lib 自带同版本 libonnxruntime.so；拿系统那份（1.20）去配 1.28 的
            # sherpa 会在链接期炸 OrtGetApiBase@VERS_1.28.2。另外本机缺运行库只降级不失败，
            # 所以「打包成功」不等于 bin/ 里有 asrd/ttsd/ocrd——装完要 ls 一眼。
            # 交叉包降级成「没有语音/OCR」= 少 11MB、打包全程绿灯、盒子上 asrd/ttsd/ocrd
            # 根本不存在（2026-12-04 实测：漏传 LITE_SYSROOT，19M 的包缩成 8.3M，只有一条
            # WARN 混在几十行输出里）。交叉包是给盒子发的，缺语音就等于发了个残包，当场失败。
            # 本机包放行：同机通常能从 /usr/lib 或 <app>/lib 找到，缺了也不影响自用。
            if [ "$CROSS_PKG" = 1 ]; then
                echo "package: [FAIL] 交叉包缺语音/OCR 运行库，asrd/ttsd/ocrd 编不出来" >&2
                echo "         交叉打包要显式给 sysroot（含 opt/voice/lib 与 usr/include/onnxruntime）：" >&2
                echo "         LITE_SYSROOT=\$HOME/arm64-sysroot LITE_BUILD_DIR=$ROOT/build-arm64 \\" >&2
                echo "         LITE_DIST_ARCH=arm64 LITE_DIST_WITH_ORT=1 ./tools/package.sh" >&2
                exit 1
            fi
        fi
        echo "package: 编语音/OCR 二进制（$_vcc → ${DIST#$ROOT/}/bin）：$_vtargets"
        if CC="$_vcc" BIN="$DIST/bin" LIB="$DIST/lib" \
           SHERPA_LIB="${VOICE_LIB_DIR:-}" ORT_LIB="${VOICE_LIB_DIR:-}" \
           ORT_INC="${VOICE_ORT_INC:-/usr/include/onnxruntime}" \
           "$ROOT/helper/build.sh" $_vtargets; then
            # 运行库随包：目标机没装 sherpa/ORT 也能直接起。rpath 是 $ORIGIN/../lib/sherpa
            # （见 helper/build.sh）。
            if [ -n "$_vlibs" ]; then
                mkdir -p "$DIST/lib/sherpa"
                cp -f "$VOICE_LIB_DIR"/libsherpa-onnx-*.so "$DIST/lib/sherpa/" 2>/dev/null || true
                # ORT 默认不随包（34MB）——但要清楚代价：三个守护都 NEEDED
                # libonnxruntime.so，而安装是 rm -rf 重铺 <app>，手工摆在 <app>/lib 的那份
                # 会被删干净（2026-11-29 实测：装完 asrd/ttsd/ocrd 全起不来）。所以要一次性
                # 自足就用 LITE_DIST_WITH_ORT=1 打一个胖包；平时让目标机自备（/usr/lib 或
                # <app>/lib）。选 1 时下面的体积闸门对这份文件放行。
                if [ "${LITE_DIST_WITH_ORT:-0}" = "1" ]; then
                    cp -f "$VOICE_LIB_DIR"/libonnxruntime.so* "$DIST/lib/sherpa/" 2>/dev/null || true
                    echo "package: 带上 libonnxruntime（$(du -h "$DIST"/lib/sherpa/libonnxruntime.so* | tail -1 | cut -f1)）"
                else
                    echo "package: 不带 libonnxruntime（34MB）；要自足打包就 LITE_DIST_WITH_ORT=1"
                fi
            fi
            # 运行库自检：这些二进制的 NEEDED 必须真的躺在包里。
            # 踩过一次：LITE_DIST_WITH_ORT 默认 0 把 libonnxruntime 剪了，二进制照样
            # NEEDED 它，包「看起来成功」，装到盒子上 asrd/ttsd/ocrd 全 exit-code 重启
            # （日志只有 version 'VERS_1.28.2' not found）。交叉包直接判失败，
            # 别让一个必须靠目标机预装的库悄悄漏出去。
            if command -v readelf >/dev/null 2>&1; then
                _miss=""
                for _t in $_vtargets; do
                    _f="$DIST/bin/$_t"
                    [ "$_t" = "libocr_simple" ] && _f="$DIST/lib/libocr_simple.so"
                    [ -f "$_f" ] || continue
                    while read -r _lib; do
                        [ -n "$_lib" ] || continue
                        case "$_lib" in
                            libc.so*|libm.so*|libdl.so*|libpthread.so*|librt.so*|\
                            ld-linux*|libgcc_s.so*|libstdc++.so*) continue ;;
                        esac
                        if [ ! -e "$DIST/lib/$_lib" ] && [ ! -e "$DIST/lib/sherpa/$_lib" ]; then
                            _miss="$_miss
  ${_f#"$DIST"/} → $_lib"
                        fi
                    done < <(readelf -d "$_f" 2>/dev/null | awk -F'[][]' '/NEEDED/{print $2}')
                done
                if [ -n "$_miss" ]; then
                    echo "package: [FAIL] 这些二进制缺运行库（包里没有，目标机也没有同版本）：$_miss" >&2
                    echo "         onnxruntime 缺失就加 LITE_DIST_WITH_ORT=1 ./tools/package.sh" >&2
                    [ "$CROSS_PKG" = 1 ] && exit 1
                    echo "package: [WARN] 本机包继续（同机通常能从 /usr/lib 找到）" >&2
                fi
            fi
        else
            echo "package: [FAIL] 语音/OCR 二进制编译失败（见上）" >&2
            exit 1
        fi
    fi
fi

# OCR 模型 14.8MB（det 4.5 + rec 10.3），占解包体积六成。OCR 是可选能力，
# 默认不随包：目标机需要时把模型目录拷过去，或设 LITE_OCR_MODELS 指向既有副本。
# 要随包分发：LITE_DIST_WITH_OCR=1 ./tools/package.sh
if [ -d "$ROOT/third_party/ocr/models/ocr" ]; then
    if [ "${LITE_DIST_WITH_OCR:-0}" = "1" ]; then
        ln -sfn "../../../third_party/ocr/models/ocr" "$DIST/models/ocr"
    else
        rmdir "$DIST/models" 2>/dev/null || true
        echo "package: 跳过 OCR 模型（14.8MB，可选能力）"
        echo "         需要时: cp -r third_party/ocr/models/ocr \$DEST/models/"
        echo "                 或 LITE_OCR_MODELS=/path/to/models/ocr"
        echo "         随包分发: LITE_DIST_WITH_OCR=1 ./tools/package.sh"
    fi
fi

# 收 NEEDED 闭包到 $DIST/lib，**递归不限层数**。
# 只收一层的代价实测过：liblite_image → libwebp.so.7 → libsharpyuv.so.0 三层，
# 包里有 webp 没有 sharpyuv，目标机 dlopen liblite_image 直接
# `libsharpyuv.so.0: cannot open shared object file`（resize 全哑）。
# 逐层展开到没有新 soname 为止；已在 DIST/lib 的跳过，天然去重也防环。
bundle_closure() {
    local -a pending=("$@") next=()
    local f so path _ cp_n=0
    while [ ${#pending[@]} -gt 0 ]; do
        next=()
        for f in "${pending[@]}"; do
            while IFS=$'\t' read -r so path _; do
                [ -n "${so:-}" ] || continue
                case "$so" in
                    libc.so.*|libm.so.*|libgcc_s.so.*|libpthread.so.*|libdl.so.*|librt.so.*|ld-linux*|libstdc++.so.*|libatomic.so.*) continue ;;
                esac
                [ -f "$DIST/lib/$so" ] && continue
                [ -n "${path:-}" ] && [ -f "$path" ] || continue
                cp -L "$path" "$DIST/lib/$so" && cp_n=$((cp_n + 1))
                next+=("$path")
            done < <(_needed_of "$f")
        done
        pending=()
        [ ${#next[@]} -gt 0 ] && pending=("${next[@]}")
    done
    [ "$cp_n" -gt 0 ] && echo "package: lib/ 随包运行库闭包 +$cp_n（含间接依赖）"
    return 0
}

if [ -f "$BUILD_DIR/liblite_image.so" ]; then
    cp "$BUILD_DIR/liblite_image.so" "$DIST/lib/"
    bundle_closure "$BUILD_DIR/liblite_image.so"
fi

# md2png 的 Markdown 解析靠 libmd4c（MIT，只依赖 libc）。目标机不一定装了
# libmd4c0（125 实机就没装，md2png 直接报「缺 libmd4c」），所以随包一份：
# helper/md2png.lua 走 libfind，$LITE_ROOT/lib/ 是它的第一候选。
for _m in libmd4c.so.0; do
    _msrc="$(_sysroot_find "$_m")"
    if [ -z "$_msrc" ] && [ "$CROSS_PKG" = 0 ]; then
        for _c in /usr/lib/*/"$_m" /lib/*/"$_m"; do
            [ -f "$_c" ] && { _msrc="$_c"; break; }
        done
    fi
    if [ -n "$_msrc" ] && [ -f "$_msrc" ] && [ ! -e "$DIST/lib/$_m" ]; then
        cp -L "$_msrc" "$DIST/lib/$_m" && echo "package: 随包 $_m（md2png 的 GFM 解析）"
    fi
done

# HTML→PNG 渲染后端：liblite_html.so + 它的私有依赖。
#
# 目标机没有 /opt/litehtml，而安装版的候选路径恰好是 $LITE_ROOT/build/liblite_html.so
# （helper/md2png.lua、web2png.lua、trending 都靠它），早先这里只打 cache/codesearch，
# 安装版一调 md2png 就报「缺 build/liblite_html.so，先跑 ./tools/build.sh」。
#
# 收谁：[ldd] 里真实解析路径落在 $LITEHTML_PREFIX（默认 /opt/litehtml）下的库 ——
# 那正是目标机不会自带的私有依赖（liblitehtml.so.0、libgumbo.so.0）。
# cairo/fontconfig/X11/freetype 这些一律跳过：它们必须用**目标机自己那份**
# （fontconfig 依赖 /etc/fonts 与系统字体目录，硬塞一份 2MB 的进包只会更难排查）。
#
# 三个 .so 摆同一目录自解析：liblite_html.so 已把 libgumbo 升成直接 NEEDED 且
# RUNPATH 是 $ORIGIN（见 CMakeLists.txt 的 lite_html 段），liblitehtml 的
# 绝对 RUNPATH 找不到 gumbo 时由本目录的 $ORIGIN 兜住。
LITEHTML_PREFIX="${LITEHTML_PREFIX:-${LITE_SYSROOT:+$LITE_SYSROOT}/opt/litehtml}"
LITEHTML_PREFIX="${LITEHTML_PREFIX:-/opt/litehtml}"
if [ -f "$BUILD_DIR/liblite_html.so" ]; then
    cp "$BUILD_DIR/liblite_html.so" "$DIST/build/"
    bundled=()
    while IFS=$'\t' read -r so path _; do
        [ -n "${so:-}" ] || continue
        [ -n "${path:-}" ] && [ -f "$path" ] || continue
        real="$(realpath "$path" 2>/dev/null || echo "$path")"
        case "$real" in
            "$LITEHTML_PREFIX"/*) ;;   # 私有依赖，随包
            *) continue ;;             # 系统库，用目标机自己的
        esac
        cp -L "$path" "$DIST/build/$so"
        bundled+=("$so")
    done < <(_needed_of "$BUILD_DIR/liblite_html.so")
    if [ ${#bundled[@]} -gt 0 ]; then
        echo "package: lite_html 随包私有依赖: ${bundled[*]}"
    else
        echo "package: [WARN] liblite_html.so 未解析出 $LITEHTML_PREFIX 下的依赖，" >&2
        echo "         目标机若缺 liblitehtml/libgumbo，html→png 起不来" >&2
    fi
fi

# _arch.sh 必须进包：install.sh / release.sh / package.sh 第一行就 source 它，
# 漏了它目标机解包后连装都装不上（报 tools/_arch.sh: No such file）。
for f in lite-lua lua.sh lite run.sh check_deps.sh build.sh test.sh install.sh package.sh release.sh launch.sh \
         ort_link.sh cuda_provider.sh see.lua cluster.sh _arch.sh serve_up.sh setup_service.sh serve_service.sh; do
    [ -f "$ROOT/tools/$f" ] && cp "$ROOT/tools/$f" "$DIST/tools/"
done
cp "$ROOT/tools/auto_unit.lua" "$DIST/tools/"

mkdir -p "$DIST/third_party/cjson/lua/5.1"
# 随包 LuaJIT：**交叉包不带**（目标机自己 apt/源码编一份，约 50 秒）。
# 理由不是架构——e_machine 校验挡得住 x86 混进 arm64 包——而是 **glibc 符号版本**：
# 交叉编出来的二进制链的是 build 机的 glibc（GLIBC_2.34 之类），目标机 glibc 更老时
# 连 exec 都进不去（`version 'GLIBC_2.34' not found`），`lite --version` 直接起不来。
# 同架构不等于可执行，所以交叉包干脆不带解释器，只带 .so；`tools/lite-lua` 会自动
# 退到 PATH 上的目标机 luajit。同架构打包（宿主 == 目标）照旧带上，那份在本机验过。
LUAJIT_SRC="${LITE_LUAJIT_DIR:-$ROOT/third_party/luajit}"
if [ -d "$LUAJIT_SRC" ] && [ "$CROSS_PKG" = 0 ]; then
    cp -r "$LUAJIT_SRC" "$DIST/third_party/"
fi
if [ "$CROSS_PKG" = 1 ]; then
    echo "package: 交叉包不带 LuaJIT 解释器 → 目标机需自带（apt install luajit 或源码 make）"
fi

# cjson.so 必须与目标架构一致，否则目标机 require "cjson" 直接 C 层报错、
# 整个 lite 起不来（现象是 `lite --version` 都跑不了，只剩 stack traceback）。
# 仓库里的 cjson.so 是**人肉拷进去的二进制**（无源码），rsync 一次源码树就可能把
# x86 副本带到 arm 宿主、再打进 arm64 包 —— 实测踩过。所以按 ELF e_machine 校验，
# 不一致就退回系统装的同架构 lua-cjson（apt lua-cjson），sysroot 里的也算一份
# （交叉打包时宿主没装 arm64 的 lua-cjson，但目标机自己那份可以 rsync 进 sysroot）。
_cjson="${ROOT}/third_party/cjson/lua/5.1/cjson.so"
_want="$WANT_MACHINE"
_got="$(_elf_machine "$_cjson")"
if [ "$_got" = "$_want" ]; then
    cp "$_cjson" "$DIST/third_party/cjson/lua/5.1/"
else
    _sys=""
    for c in /usr/lib/*/lua/5.1/cjson.so /usr/lib/lua/5.1/cjson.so \
             ${LITE_SYSROOT:+$LITE_SYSROOT/usr/lib/lua/5.1/cjson.so} \
             ${LITE_SYSROOT:+$LITE_SYSROOT/usr/lib/*/lua/5.1/cjson.so}; do
        [ -f "$c" ] && [ "$(_elf_machine "$c")" = "$_want" ] && { _sys="$c"; break; }
    done
    if [ -n "$_sys" ]; then
        cp -L "$_sys" "$DIST/third_party/cjson/lua/5.1/cjson.so"
        echo "package: 仓库 cjson.so 架构为 ${_got:-?}（目标 ${_want}），改用系统 $_sys"
    else
        echo "package: [WARN] cjson.so 架构为 ${_got:-?}、目标是 ${_want}，且本机没有同架构副本" >&2
        echo "         目标机 apt install lua-cjson，或用工具链重编 cjson 再打包" >&2
        cp "$_cjson" "$DIST/third_party/cjson/lua/5.1/" || true
    fi
fi

# ---------------- 终局架构闸门（必须在所有 cp 之后） ----------------
# 踩过一次（2026-11-30）：交叉打包忘了 `--build-dir build-arm64`，BUILD_DIR 还是宿主
# 的 build/，于是 x86-64 的 liblite_cache/liblite_image/liblite_html 原样进了 arm64 包。
# 打包一路绿灯，盒子上 lite 自己都起不来：
#   cannot load liblite_cache.so; tried: …/build/liblite_cache.so（架构 x86-64，本机 arm64）
# 比缺库更难查——缺库至少报的是库名。helper/ 的宿主 .so 本来就该剪（见上），
# bin/lib/build 里冒出非目标架构只有一个解释：打包输入错了，当场失败。
if [ "$CROSS_PKG" = 1 ]; then
    _bad=""
    for f in "$DIST"/bin/* "$DIST"/lib/*.so* "$DIST"/build/*.so*; do
        [ -f "$f" ] || continue
        [ "$(head -c4 "$f" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || continue   # 非 ELF（脚本/文本）跳过
        [ "$(_elf_machine "$f" || true)" = "$WANT_MACHINE" ] && continue
        _bad="$_bad
  ${f#"$DIST"/}（e_machine=$(_elf_machine "$f" || echo ?)，目标 $WANT_MACHINE）"
    done
    if [ -n "$_bad" ]; then
        echo "package: [FAIL] 宿主架构的二进制被塞进 $LITE_DIST_NAME：$_bad" >&2
        echo "         先交叉编再指向它打包（package.sh 没有 --build-dir，用环境变量）：" >&2
        echo "           ./tools/cross.sh --arch arm64                       # 产物进 build-arm64/" >&2
        echo "           LITE_BUILD_DIR=$ROOT/build-arm64 LITE_DIST_ARCH=arm64 ./tools/package.sh" >&2
        exit 1
    fi
fi

# 逐个 chmod，缺文件只跳过。上面复制是 `[ -f ] && cp` 容错的，这里若一把 chmod 全集，
# 源码树没同步到后加的工具（serve_up.sh 这类）就整体失败：set -e 下脚本立即退出，
# 后面的 strip/tar 全不跑，dist 里的 tar.gz 停在上一次的旧产物 —— 看起来「打包成功」，
# 实际装出去的是旧代码。这个坑在 121 上真实踩到过一次。
for f in lite-lua lua.sh lite run.sh check_deps.sh build.sh test.sh install.sh package.sh \
         release.sh launch.sh ort_link.sh cuda_provider.sh cluster.sh serve_up.sh setup_service.sh serve_service.sh; do
    [ -f "$DIST/tools/$f" ] && chmod +x "$DIST/tools/$f"
done

if command -v strip >/dev/null 2>&1; then
    strip --strip-unneeded "$DIST/third_party/luajit/src/luajit" 2>/dev/null || true
fi

# 自检：tar -h 会解引用软链，万一混进系统库，包会瞬间膨胀。
# 这里给一个大文件闸门，超了就报错而不是静默产出胖包。
DIST_MAX_FILE_MB="${LITE_DIST_MAX_FILE_MB:-16}"
# 例外：显式要的 libonnxruntime（LITE_DIST_WITH_ORT=1）是语音/OCR 守护的运行库，
# 34MB 是它的真实体积，不是「误打包系统库」。
# 必须是**数组**而不是空字符串：`"${_ort_exempt[@]}"` 对空标量会展开成一个空参数，
# find 收到 `''` 就报「No such file」退 1，stderr 又被 2>/dev/null 吞掉，
# pipefail + set -e 直接把脚本杀掉 —— 现象和下面注释里那个坑一模一样：
# tar 不跑，dist 里的 tar.gz 停在上一次的旧产物，「看起来打包成功」装出去的是旧代码。
_ort_exempt=()
[ "${LITE_DIST_WITH_ORT:-0}" = "1" ] && _ort_exempt=( ! -path "$DIST/lib/sherpa/libonnxruntime.so*" )
# `| head -5` 在这里是颗雷：超限文件多于 5 个时，head 读够就退出，sort 继续写
# 拿到 SIGPIPE → 141 → pipefail + set -e 当场杀脚本，后面 tar 不跑，dist 里的
# tar.gz 停在上一次 —— 正是上面那段注释描述的「看起来打包成功、装出去是旧代码」。
# awk 读完整个输入才退，没有 SIGPIPE。
big="$(find "$DIST" -type f -size +"${DIST_MAX_FILE_MB}"M "${_ort_exempt[@]}" -printf '%s %p\n' 2>/dev/null | sort -rn | awk 'NR<=5')"
if [ -n "$big" ]; then
    echo "package: 以下文件超过 ${DIST_MAX_FILE_MB}MB，疑似误打包系统库：" >&2
    echo "$big" | while read -r sz f; do
        printf '  %6sMB  %s\n' "$((sz / 1024 / 1024))" "${f#"$DIST"/}" >&2
    done
    echo "  确认要打包就设 LITE_DIST_MAX_FILE_MB=<更大的值>" >&2
    exit 1
fi

tar -czhf "$ROOT/dist/$LITE_DIST_NAME.tar.gz" -C "$ROOT/dist" "$LITE_DIST_NAME"
echo "package: $ROOT/dist/$LITE_DIST_NAME.tar.gz ($(du -h "$ROOT/dist/$LITE_DIST_NAME.tar.gz" | cut -f1))"
