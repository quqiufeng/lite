#!/bin/bash
# helper/build.sh — 编译 helper/ 里的本地 C 组件（语音 / OCR 常驻服务）
#
# 这些不是 lite 的进程内插件（那些走 `native build`），而是独立的二进制 + 一个
# 给 FFI 用的 .so，装进 lite 的数据目录后由 systemd / 插件调用。
#
#   ./helper/build.sh              # 全部
#   ./helper/build.sh asrd asrctl  # 指定组件
#   ./helper/build.sh libocr_simple
#
# 产物落位（默认 $LITE_HOME/{bin,lib}）：
#   bin/asrd bin/asrctl bin/lite-rms bin/ttsd bin/ocrd   lib/libocr_simple.so
#
# 可覆盖的环境变量：
#   LITE_HOME   默认 ~/.local/share/lite
#   SHERPA_LIB  sherpa-onnx 的 .so 目录，默认 $LITE_HOME/lib/sherpa
#   ORT_LIB     libonnxruntime 的 .so 目录，默认 $LITE_HOME/lib（找不到再试 ~/lib/ort）
#   ORT_INC     onnxruntime_c_api.h 所在目录，默认 /usr/include/onnxruntime
#   CC         默认 cc
#
# ⚠️ 三条踩过的坑（改这里之前先看）：
#   1. 一律先编到 /tmp/<x>.new 再 mv：`cc -o 目标` 会先删旧二进制，
#      链接失败就落得「旧的也没了」，守护进程当场起不来。
#   2. `-lm` 不能漏（sqrt 在 asrd/lite-rms/ocr 里都用）。
#   3. OCR 必须链 ORT 1.29（apt 的 1.21 在 dlopen 阶段 SIGILL）；
#      链接时按名字找 `libonnxruntime.so.1.29.0` 更保险，见 orf_flags()。
set -u

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
LITE_HOME=${LITE_HOME:-$HOME/.local/share/lite}
BIN=${BIN:-$LITE_HOME/bin}
LIB=${LIB:-$LITE_HOME/lib}
SHERPA_LIB=${SHERPA_LIB:-$LIB/sherpa}
ORT_INC=${ORT_INC:-/usr/include/onnxruntime}
CC=${CC:-cc}
JOBS=$(nproc 2>/dev/null || echo 1)
# 产物装到 <app>/bin，运行库在 <app>/lib/sherpa 与 <app>/lib：rpath 一律用 $ORIGIN 相对。
# 别写绝对路径——交叉编时那是**编译机**的 $SHERPA_LIB（如 ~/arm64-sysroot/opt/voice/lib），
# 目标机上不存在，只能靠 unit 里的 LD_LIBRARY_PATH 兜底；哪天忘了那条就 "cannot open
# shared object"。单引号是刻意的：让 `$ORIGIN` 原样进 ELF，不在这里展开。
RPATH='$ORIGIN/../lib/sherpa:$ORIGIN/../lib'

# ORT 的 .so 目录：显式 > $LIB > ~/lib/ort。永远挑 1.29 那份，别让 ld 绑回 1.21。
orf_dir() {
    local d
    for d in ${ORT_LIB:-} "$LIB" "$HOME/lib/ort" /root/lib/ort; do
        [ -n "$d" ] || continue
        if ls "$d"/libonnxruntime.so.1.29* >/dev/null 2>&1 || ls "$d"/libonnxruntime.so >/dev/null 2>&1; then
            echo "$d"; return 0
        fi
    done
    return 1
}

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '    ok   %s (%s)\n' "$1" "$(stat -c %s "$1" 2>/dev/null || echo '?')B"; }
die()  { printf '\033[31m!!  %s\033[0m\n' "$*"; exit 1; }

need() {
    command -v "$CC" >/dev/null || die "没有编译器：$CC"
    mkdir -p "$BIN" "$LIB"
}

# 编一个可执行：src → $BIN/name
build_exe() {
    local name=$1 src=$2; shift 2
    [ -f "$HERE/$src" ] || die "源码不存在：helper/$src"
    say "cc $src → $BIN/$name"
    "$CC" -O2 -o "/tmp/$name.new" "$HERE/$src" "$@" || die "$name 编译失败"
    mv "/tmp/$name.new" "$BIN/$name"
    ok "$BIN/$name"
}

t_asrd() {
    need
    [ -d "$SHERPA_LIB" ] || die "缺 sherpa-onnx 运行库：$SHERPA_LIB（见 arm64fix.md §12.1）"
    build_exe asrd asrsrc/asrd.c -I"$HERE/asrsrc" -L"$SHERPA_LIB" \
        -lsherpa-onnx-c-api -lonnxruntime -lm -Wl,-rpath,"$RPATH"
}
t_onlinetest() {
    need
    say "cc onlinetest → /tmp/onlinetest（基测器，不装）"
    "$CC" -O2 -o /tmp/onlinetest "$HERE/asrsrc/onlinetest.c" -I"$HERE/asrsrc" \
        -L"$SHERPA_LIB" -lsherpa-onnx-c-api -lonnxruntime -lm -Wl,-rpath,"$SHERPA_LIB" \
        || die "onlinetest 编译失败"
}
t_asrctl() { need; build_exe asrctl asrsrc/asrctl.c; }          # 只链 libc
t_lite_rms() { need; build_exe lite-rms asrsrc/rms.c -lm; }     # 每帧调一次，越小越好
t_ttsd() {
    need
    [ -d "$SHERPA_LIB" ] || die "缺 sherpa-onnx 运行库：$SHERPA_LIB"
    [ -f "$HERE/ttssrc/c-api.h" ] || die "缺 helper/ttssrc/c-api.h"
    build_exe ttsd ttssrc/ttsd.c -I"$HERE/ttssrc" -L"$SHERPA_LIB" \
        -lsherpa-onnx-c-api -lonnxruntime -lm -Wl,-rpath,"$RPATH"
}
t_libocr_simple() {
    need
    local od; od=$(orf_dir) || die "缺 libonnxruntime（1.29）：先按 arm64fix.md §3.2 放好"
    [ -d "$ORT_INC" ] || die "缺 onnxruntime 头文件：$ORT_INC（apt install onnxruntime-dev 或从 wheel 取）"
    say "cc -shared ocr_simple.c → $LIB/libocr_simple.so (ORT: $od)"
    # 与可执行同理：这个 .so 由 lua/ffi/ocr.lua 从 <app>/lib 加载，ORT 在 <app>/lib
    # 或 <app>/lib/sherpa，rpath 用 $ORIGIN 相对，别写编译机路径。
    "$CC" -O2 -fPIC -shared -I"$ORT_INC" "$HERE/ocrsrc/ocr_simple.c" \
        -o "/tmp/libocr_simple.so.new" -L"$od" -lonnxruntime -lm \
        -Wl,-rpath,'$ORIGIN:$ORIGIN/sherpa' || die "libocr_simple.so 编译失败"
    mv "/tmp/libocr_simple.so.new" "$LIB/libocr_simple.so"
    ok "$LIB/libocr_simple.so"
}
t_ocrd() {
    need
    local od; od=$(orf_dir) || die "缺 libonnxruntime（1.29）"
    # ocrd.c 只用 ocr_simple_* 的外部声明，实现必须一起编进来：
    # 单编 ocrd.c 会 undefined reference to ocr_simple_create（踩过）。
    build_exe ocrd ocrsrc/ocrd.c "$HERE/ocrsrc/ocr_simple.c" \
        -I"$HERE/ocrsrc" -I"$ORT_INC" -L"$od" -lonnxruntime -lm -Wl,-rpath,"$RPATH"
}
t_bench() {
    need
    local od; od=$(orf_dir) || die "缺 libonnxruntime（1.29）"
    say "cc bench → /tmp/ocrbench（拆加载/推理耗时，不装）"
    "$CC" -O2 -o /tmp/ocrbench "$HERE/ocrsrc/bench.c" -I"$ORT_INC" \
        -L"$od" -lonnxruntime -lm || die "bench 编译失败"
}

ALL="asrd asrctl lite-rms ttsd libocr_simple ocrd"
targets=${*:-$ALL}
for t in $targets; do
    case $t in
        asrd)           t_asrd ;;
        asrctl)         t_asrctl ;;
        lite-rms)       t_lite_rms ;;
        ttsd)           t_ttsd ;;
        libocr_simple)  t_libocr_simple ;;
        ocrd)           t_ocrd ;;
        onlinetest)     t_onlinetest ;;
        bench)          t_bench ;;
        all)            for x in $ALL; do "$0" "$x" || exit 1; done ;;
        *)              die "不认识的组件：$t（可用：$ALL onlinetest bench all）" ;;
    esac
done
say "done → $BIN , $LIB"
