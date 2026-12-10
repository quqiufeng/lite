#!/usr/bin/env bash
# 检查 lite 运行依赖：LuaJIT / cjson / libcurl / 构建工具。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0

echo "== lite dependencies =="

if [ -x "$ROOT/third_party/luajit/src/luajit" ]; then
    echo "[OK]   luajit   bundled"
else
    if command -v luajit >/dev/null 2>&1; then
        echo "[OK]   luajit   $(luajit -v 2>&1 | awk 'NR==1')"
    else
        echo "[FAIL] luajit   missing"
        fail=1
    fi
fi

"$ROOT/tools/lite-lua" -e '
local deps = require("core.deps")
local ok, rows = deps.check()
for _, r in ipairs(rows) do
  io.write(string.format("[%s]   %-8s %s\n", r.ok and "OK" or "FAIL", r.name, r.detail))
  if not r.ok then os.exit(1) end
end
' || fail=1

for c in gcc cmake pkg-config; do
    if command -v "$c" >/dev/null 2>&1; then
        echo "[OK]   $c"
    else
        echo "[WARN] $c missing (needed later for native launcher)"
    fi
done

if pkg-config --exists x11 2>/dev/null; then
    echo "[OK]   x11     $(pkg-config --modversion x11)"
else
    echo "[FAIL] x11     missing (X11 capture)"
    fail=1
fi

for p in libpng libjpeg libwebp; do
    if pkg-config --exists "$p" 2>/dev/null; then
        echo "[OK]   $p     $(pkg-config --modversion "$p")"
    else
        echo "[FAIL] $p     missing (native image resize)"
        fail=1
    fi
done

for p in sdl2 SDL2_ttf; do
    if pkg-config --exists "$p" 2>/dev/null; then
        echo "[OK]   $p     $(pkg-config --modversion "$p")"
    else
        echo "[WARN] $p     missing (optional, ./tools/run.sh --gui)"
    fi
done

# 语音输入（仅 TUI，可选）：ffmpeg + SenseVoice CLI + gguf 模型，全都不打包
SV_BIN="${SENSEVOICE_BIN:-/opt/SenseVoice.cpp/bin/sense-voice-main}"
SV_MODEL="${SENSEVOICE_MODEL:-/data/models/sense-voice-small-q4_k.gguf}"
if command -v ffmpeg >/dev/null 2>&1; then
    echo "[OK]   ffmpeg   $(ffmpeg -version 2>/dev/null | awk 'NR==1' | cut -d' ' -f1-3) (voice, optional)"
else
    echo "[WARN] ffmpeg   missing (optional, 语音模式不可用：sudo apt install ffmpeg)"
fi
if [ -x "$SV_BIN" ] && [ -f "$SV_MODEL" ]; then
    echo "[OK]   ASR      $(basename "$SV_BIN") + $(basename "$SV_MODEL") (voice, cpu, optional)"
elif [ -x "$SV_BIN" ]; then
    echo "[INFO] ASR      CLI 就绪，缺模型 (optional, 设 SENSEVOICE_MODEL，当前 $SV_MODEL)"
else
    echo "[INFO] ASR      not installed (optional, 语音模式关闭；见 README「可选 · 语音输入」)"
fi

# 交叉打包语音/OCR 守护（可选）：目标架构 gcc + sysroot 里的 sherpa/ORT
XCC="${CROSS_CC:-aarch64-linux-gnu-gcc}"
if command -v "$XCC" >/dev/null 2>&1; then
    echo "[OK]   $XCC (交叉编 asrd/ttsd/ocrd，optional)"
    # 与 build_arm64.sh / cross.sh 同一顺序：优先 -236（bookworm / glibc 2.36），
    # 再退 arm64-sysroot。三处一起改，否则这里报的「缺 sherpa/ORT」和真正编时
    # 用的不是同一棵树。
    if [ -z "${LITE_SYSROOT:-}" ]; then
        if [ -d "$HOME/arm64-sysroot-236" ]; then
            LITE_SYSROOT="$HOME/arm64-sysroot-236"
        elif [ -d "$HOME/arm64-sysroot" ]; then
            LITE_SYSROOT="$HOME/arm64-sysroot"
        fi
    fi
    _sr="${LITE_SYSROOT:-$HOME/arm64-sysroot}"
    if [ -f "$_sr/opt/voice/lib/libsherpa-onnx-c-api.so" ] && [ -f "$_sr/opt/voice/lib/libonnxruntime.so" ]; then
        echo "[OK]   sysroot  $_sr/opt/voice/lib (sherpa-onnx + ORT)"
    else
        echo "[INFO] sysroot  $_sr 缺 opt/voice/lib 下的 sherpa-onnx / ORT (optional, 打包会跳过语音守护)"
    fi
else
    echo "[INFO] $XCC not installed (optional, 交叉包不含语音/OCR 守护；sudo apt install gcc-aarch64-linux-gnu)"
fi

for c in cc c++; do
    if command -v "$c" >/dev/null 2>&1; then
        echo "[OK]   $c"
    else
        echo "[WARN] $c missing (native helper build)"
    fi
done

OCR_LIB="${LITE_OCR_LIB:-$ROOT/lib/libocr_simple.so}"
OCR_MODELS="${LITE_OCR_MODELS:-$ROOT/models/ocr/}"
[ -f "$OCR_LIB" ] || OCR_LIB="$ROOT/third_party/ocr/lib/libocr_simple.so"
[ -f "$OCR_MODELS/ch_PP-OCRv4_det_infer.onnx" ] || OCR_MODELS="$ROOT/third_party/ocr/models/ocr/"
if [ -f "$OCR_LIB" ] && [ -f "$OCR_MODELS/ch_PP-OCRv4_det_infer.onnx" ]; then
    echo "[OK]   OCR      PP-OCRv4 (optional)"
elif [ -f "$OCR_LIB" ]; then
    # lib 在、模型不在：OCR 是可选项，dist 默认不带模型，这不算失败
    echo "[INFO] OCR      lib 就绪，未装模型（可选：拷 models 或设 LITE_OCR_MODELS）"
else
    echo "[WARN] OCR      missing lib (ocr tool disabled)"
fi

# 回归：lite 不得通过 LD_LIBRARY_PATH 注入自带 .so。
# 该变量会被子进程继承，随包附带的 libonnxruntime.so.1 会遮蔽系统同名库
# （缺 VERS_1.20.1 等版本符号），使依赖系统 onnxruntime 的外部工具静默失败。
if [ -f "$OCR_LIB" ] && [ -f "$OCR_MODELS/ch_PP-OCRv4_det_infer.onnx" ]; then
    if env -u LD_LIBRARY_PATH LITE_ROOT="$ROOT" "$ROOT/tools/lite-lua" -e '
local ok, m = pcall(require, "ffi.ocr")
local ready, err = ok and m.ready()
if not ready then io.stderr:write(tostring(err) .. "\n"); os.exit(1) end
' >/dev/null 2>&1; then
        echo "[OK]   ocr      self-contained (no LD_LIBRARY_PATH needed)"
    else
        echo "[FAIL] ocr      requires LD_LIBRARY_PATH (would shadow system libs)"
        fail=1
    fi
fi

# onnxruntime 核心库：不打包（25MB），靠 ort_link.sh 接系统库
ORT_CORE="$ROOT/third_party/ocr/lib/libonnxruntime.so.1"
[ -f "$ORT_CORE" ] || ORT_CORE="$ROOT/lib/libonnxruntime.so.1"
if [ -f "$ORT_CORE" ]; then
    echo "[OK]   ocr-core $(du -h "$ORT_CORE" | cut -f1)  $(readlink -f "$ORT_CORE")"
else
    echo "[INFO] ocr-core missing (./tools/ort_link.sh link 接入系统 onnxruntime)"
fi

# CUDA provider：不打包，靠软链接接入系统里版本匹配的那份
CUDA_LINK="$ROOT/third_party/ocr/lib/libonnxruntime_providers_cuda.so"
if [ -L "$CUDA_LINK" ]; then
    if [ -f "$(readlink -f "$CUDA_LINK" 2>/dev/null)" ]; then
        echo "[OK]   ocr-cuda linked -> $(readlink "$CUDA_LINK")"
    else
        echo "[WARN] ocr-cuda dangling link（./tools/cuda_provider.sh unlink）"
    fi
elif [ -f "$CUDA_LINK" ]; then
    echo "[WARN] ocr-cuda 实体文件 $(du -h "$CUDA_LINK" | cut -f1)，不应随包：改用 --link"
else
    echo "[INFO] ocr-cuda not linked (CPU only; 单图更快)"
fi

if command -v tmux >/dev/null 2>&1; then
    echo "[OK]   tmux     $(tmux -V 2>/dev/null || echo present)"
else
    echo "[WARN] tmux missing (tui.smoke skipped)"
fi

# litehtml（HTML→PNG 渲染后端 liblite_html.so）：编译期要 /opt/litehtml 的头与库，
# 运行期靠随包的三件套（build/liblite_html.so + liblitehtml.so.0 + libgumbo.so.0，见
# tools/package.sh），目标机不需要 /opt/litehtml。所以这里先判「能不能跑」，
# 再判「源码树里能不能编」——安装版只关心前者。
if [ -f "$ROOT/build/liblite_html.so" ]; then
    echo "[OK]   liblite_html $ROOT/build/liblite_html.so"
    # 「能不能跑」只认加载器的答案：ldd 解不出来才算坏。源码树里这两个私有库通常不在
    # build/ 兄弟位，而是靠 RUNPATH 的 /opt/litehtml/build-pic 兜底（$ORIGIN 只是给安装
    # 版用的第一顺位）——以前这里只数兄弟文件，于是源码树永远报「缺件→加载失败」，
    # 正好踩中 AGENTS.md 警告的那种误读：命令其实好使。
    missing_priv=()
    for so in liblitehtml.so.0 libgumbo.so.0; do
        [ -f "$ROOT/build/$so" ] || missing_priv+=("$so")
    done
    unresolved="$(ldd "$ROOT/build/liblite_html.so" 2>/dev/null | grep 'not found' || true)"
    if [ -z "$unresolved" ]; then
        if [ ${#missing_priv[@]} -eq 0 ]; then
            echo "[OK]   lite_html 私有依赖随包 (liblitehtml.so.0, libgumbo.so.0)"
        else
            echo "[OK]   lite_html 私有依赖由 RUNPATH 解析：$(ldd "$ROOT/build/liblite_html.so" \
                | grep -oE '/([^ ]*)(liblitehtml|libgumbo)\.so\.0' | tr '\n' ' ')"
            echo "[INFO] build/ 里没有 ${missing_priv[*]} 兄弟副本 → 只能在本机跑，打包/安装要 ./tools/release.sh"
        fi
    else
        echo "[WARN] liblite_html.so 加载器解不出依赖 → html->png 会失败："
        echo "$unresolved" | sed 's/^/         /'
        echo "         源码树可 ./tools/build.sh 重编，安装版 ./tools/release.sh"
    fi
else
    echo "[INFO] build/liblite_html.so missing (html->png 不可用；./tools/build.sh 生成)"
fi
LI_HEAD="${LITEHTML_INC:-/opt/litehtml/include}"
LI_LIB="${LITEHTML_LIB:-/opt/litehtml/build-pic/liblitehtml.so}"
if [ -f "$LI_HEAD/litehtml.h" ] && [ -f "$LI_LIB" ]; then
    echo "[OK]   litehtml 编译期 $LI_LIB"
elif pkg-config --exists cairo 2>/dev/null && [ -f "$LI_LIB" ]; then
    echo "[OK]   litehtml 编译期 $LI_LIB (headers under $LI_HEAD)"
else
    echo "[INFO] litehtml 编译期缺失 (从源码构建 html->png 才需要 /opt/litehtml)"
fi
# litehtml 的 HTML 解析器：编译期用来链接，运行期随包
LI_GUMBO="${LITEHTML_GUMBO:-/opt/litehtml/build-pic/src/gumbo/libgumbo.so.0}"
if [ -f "$LI_GUMBO" ]; then
    echo "[OK]   libgumbo  $LI_GUMBO"
elif [ -f "$ROOT/build/libgumbo.so.0" ]; then
    echo "[OK]   libgumbo  随包 ($ROOT/build/libgumbo.so.0)"
else
    echo "[WARN] libgumbo missing ($LI_GUMBO 与 build/) → liblite_html.so 加载失败"
fi
# 随包字体（helper/assets）：cairo 无回退，缺了中文/★ 静默出方框
for f in DroidSansFallbackFull.ttf DejaVuSansMono.ttf; do
    FP="$ROOT/helper/assets/$f"
    if [ -f "$FP" ]; then
        echo "[OK]   font     $f"
    else
        echo "[WARN] font missing helper/assets/$f → 中文/★ 渲染成方框"
    fi
done

# SVG→PNG（lua/trace/svgpng.lua，trace render 与 charts 出图共用这套后端）：
# cairo + librsvg 靠 dlopen 系统库，缺了只在出图那一刻报错，所以这里直接真渲一张小图验到底
# ——dlopen 成功不等于符号在（rsvg_handle_render_document 是 librsvg 2.46+ 才有的）。
# 缺件不算 FAIL：.svg 输出照样能用，只是没有 PNG。
SVGPNG_OUT=$("$ROOT/tools/lite-lua" -e '
local ok, png = pcall(require, "trace.svgpng")
if not ok then io.write("ERR=" .. tostring(png)); os.exit(0) end
local c, r = png.backend()
if not c then io.write("ERR=libcairo/librsvg 未加载"); os.exit(0) end
local svg = [[<svg xmlns="http://www.w3.org/2000/svg" width="24" height="16"><rect width="24" height="16" fill="#333"/></svg>]]
local path = "/tmp/.checkdeps-svgpng.png"
local okr, info = png.render(svg, path)
os.remove(path)
if not okr then io.write("ERR=" .. tostring(info)); os.exit(0) end
io.write(string.format("OK=%s + %s (%dx%d)", c, r, info.w, info.h))
' 2>&1 | tail -1) || SVGPNG_OUT="ERR=probe crashed"
case "$SVGPNG_OUT" in
    OK=*) echo "[OK]   svg->png ${SVGPNG_OUT#OK=}" ;;
    *)    echo "[WARN] svg->png ${SVGPNG_OUT#ERR=} → trace render / charts 只能出 .svg" ;;
esac

# codesearch（可选）：语义搜索需要 tokenizers-cpp 静态库、ONNX Runtime、Jina 模型。
# 词法/符号/调用图/数据流只需要 ctags + jansson；缺 tokenizers 时 CMake 会跳过
# lite_codesearch target，helper/lens.lua 不可用但其余功能不受影响。
# 静态库按架构分目录（lib/tokenizers-cpp vs lib/tokenizers-cpp-aarch64），选目录的逻辑
# 在 CMakeLists.txt:151；这里跟着 uname 报本机该用哪份，别让人对着 x86 的 .a 猜。
CS_TOK_SUFFIX=""
case "$(uname -m)" in
    aarch64|arm64) [ -d "$ROOT/third_party/codesearch/lib/tokenizers-cpp-aarch64" ] && CS_TOK_SUFFIX="-aarch64" ;;
esac
CS_TOK="${LITE_CS_TOKENIZERS_DIR:-$ROOT/third_party/codesearch/lib/tokenizers-cpp$CS_TOK_SUFFIX}"
if [ -f "$CS_TOK/libtokenizers_c.a" ]; then
    echo "[OK]   codesearch tokenizers $CS_TOK"
else
    echo "[INFO] codesearch tokenizers missing ($CS_TOK/libtokenizers_c.a) → lite_codesearch 不构建"
    echo "       （交叉编：third_party/codesearch/tools/build-tokenizers.sh --arch aarch64）"
fi
if [ -f /usr/include/jansson.h ] || pkg-config --exists jansson 2>/dev/null; then
    echo "[OK]   jansson  $(pkg-config --modversion jansson 2>/dev/null || echo present)"
else
    echo "[WARN] jansson missing (codesearch import/query 链接失败)"
fi
if command -v ctags >/dev/null 2>&1; then
    echo "[OK]   ctags    $(ctags --version 2>/dev/null | awk 'NR==1')"
else
    echo "[WARN] ctags missing (codesearch index 不可用)"
fi
CS_MD="${LITE_CS_MODEL_DIR:-/opt/models}"
if [ -f "$CS_MD/jina-embeddings-v2-base-code/model.onnx" ]; then
    echo "[OK]   codesearch model $CS_MD/jina-embeddings-v2-base-code"
else
    echo "[INFO] codesearch model missing (语义搜索跳过；词法/符号仍可用)"
fi
CS_ORT="${LITE_ORT_LIB:-/data/venv/onnxruntime-linux-x64-gpu-1.20.1/lib/libonnxruntime.so.1}"
if [ -f "$CS_ORT" ]; then
    echo "[OK]   codesearch onnxruntime $CS_ORT"
else
    echo "[INFO] codesearch onnxruntime missing（设 LITE_ORT_LIB 指向 libonnxruntime.so.1）"
fi
if [ -f "$ROOT/build/liblite_codesearch.so" ]; then
    echo "[OK]   codesearch lib build/liblite_codesearch.so"
fi

if [ "$fail" -ne 0 ]; then
    echo "== dependencies missing =="
    exit 1
fi
echo "== deps ok =="
