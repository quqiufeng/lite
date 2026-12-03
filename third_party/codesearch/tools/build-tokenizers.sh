#!/usr/bin/env bash
# 重新构建 third_party/codesearch/lib/tokenizers-cpp[-<arch>]/*.a
#
# 源码已随仓库放在 third_party/codesearch/tokenizers-cpp/（含 sentencepiece/msgpack）。
# 只有升级 tokenizers-cpp / 换架构时才需要跑本脚本。
# 需要：cmake >= 3.19、C++17 编译器、Rust/cargo（git 仅外部源码时需要）。
#
# 用法：
#   third_party/codesearch/tools/build-tokenizers.sh                    # 本机 x86_64
#   third_party/codesearch/tools/build-tokenizers.sh --arch aarch64      # 交叉编 aarch64（盒子）
#   TOKENIZERS_CPP_SRC=/path/to/external/clone third_party/codesearch/tools/build-tokenizers.sh
#   TOKENIZERS_CPP_REV=<sha> third_party/codesearch/tools/build-tokenizers.sh   # 仅外部 clone 生效
#
# **产物按架构分目录**：lib/tokenizers-cpp（x86_64）、lib/tokenizers-cpp-aarch64。
# CMakeLists.txt 里按 CMAKE_SYSTEM_PROCESSOR 选目录——别架构的 .a 交给 ld 不一定报错，
# 它可能照收，最后出个 exec format error 的 .so（或更糟：链接通过、目标机起不来）。
# 这正是 arm64 发布包里 lite_codesearch 长期缺席的根因：目录里只有 x86 的 .a。
#
# 交叉编的额外前提（--arch aarch64）：
#   rustup target add aarch64-unknown-linux-gnu     # 脚本会自动补
#   sudo apt install g++-aarch64-linux-gnu
#   LITE_SYSROOT（默认 ~/arm64-sysroot，造法见 README「交叉编译」）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DEST_INC="$ROOT/third_party/codesearch/include/tokenizers-cpp"
SRC="${TOKENIZERS_CPP_SRC:-$ROOT/third_party/codesearch/tokenizers-cpp}"
REV="${TOKENIZERS_CPP_REV:-c586c52f93f7b060753bd2388eb96a105cb7374d}"
JOBS="${JOBS:-$(nproc)}"

usage() {
    cat <<'EOF'
用法: third_party/codesearch/tools/build-tokenizers.sh [--arch x86_64|aarch64]
  --arch ARCH   目标架构（默认 x86_64=本机原生；aarch64=交叉编给盒子）
  --clean       先删 .build 下对应的构建目录
  -h, --help
EOF
}

ARCH="x86_64"
CLEAN=0
while [ $# -gt 0 ]; do
    case "$1" in
        --arch)  ARCH="${2:-}"; shift 2 ;;
        --clean) CLEAN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage; exit 2 ;;
    esac
done

case "$ARCH" in
    x86_64)
        RUST_TARGET=""
        CROSS_PREFIX=""
        DEST_LIB="$ROOT/third_party/codesearch/lib/tokenizers-cpp"
        BUILD="${TOKENIZERS_CPP_BUILD:-$ROOT/third_party/codesearch/.build/tokenizers-build}"
        ;;
    aarch64|arm64)
        ARCH="aarch64"
        RUST_TARGET="aarch64-unknown-linux-gnu"
        CROSS_PREFIX="aarch64-linux-gnu-"
        DEST_LIB="$ROOT/third_party/codesearch/lib/tokenizers-cpp-aarch64"
        BUILD="${TOKENIZERS_CPP_BUILD:-$ROOT/third_party/codesearch/.build/tokenizers-build-aarch64}"
        SYSROOT="${LITE_SYSROOT:-$HOME/arm64-sysroot}"
        if [ ! -d "$SYSROOT/usr/lib/aarch64-linux-gnu" ]; then
            echo "ERROR: LITE_SYSROOT 不可用：$SYSROOT（缺 usr/lib/aarch64-linux-gnu）" >&2
            exit 1
        fi
        for t in gcc g++ ar; do
            command -v "${CROSS_PREFIX}${t}" >/dev/null || {
                echo "ERROR: 缺 ${CROSS_PREFIX}${t}（sudo apt install gcc-aarch64-linux-gnu g++-aarch64-linux-gnu）" >&2
                exit 1
            }
        done
        ;;
    *) echo "ERROR: 不支持的架构 $ARCH（只有 x86_64 / aarch64）" >&2; exit 2 ;;
esac

SPM_BUILD="$ROOT/third_party/codesearch/.build/spm-$ARCH"
CARGO_TARGET_DIR_ARG="$ROOT/third_party/codesearch/.build/tok-$ARCH"
[ "$CLEAN" = 1 ] && rm -rf "$BUILD" "$SPM_BUILD" "$CARGO_TARGET_DIR_ARG"

mkdir -p "$DEST_LIB" "$DEST_INC" "$BUILD" "$(dirname "$SRC")"

if [ ! -f "$SRC/CMakeLists.txt" ]; then
    echo "== no vendored source at $SRC; clone $REV"
    if [ ! -d "$SRC/.git" ]; then
        git clone --recursive https://github.com/mlc-ai/tokenizers-cpp.git "$SRC"
    fi
    git -C "$SRC" fetch --tags origin
    git -C "$SRC" checkout "$REV"
    git -C "$SRC" submodule update --init --recursive
else
    echo "== using source at $SRC (target: $ARCH)"
fi

# ---------- 1) Rust 静态库 libtokenizers_c.a ----------
# 走 cmake 外壳只为复用它的 cargo 调用约定；交叉时手敲 cargo 反而更直接，见下。
if [ -z "$RUST_TARGET" ]; then
    echo "== cmake build (-j$JOBS) -> $BUILD"
    cmake -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release
    cmake --build "$BUILD" -j"$JOBS"

    TOK_C="$BUILD/libtokenizers_c.a"
    TOK_CPP="$BUILD/libtokenizers_cpp.a"
    # 注意：这里不能用 `find … | head -n1`——`set -o pipefail` 下 head 提前关管道给
    # find 发 SIGPIPE，脚本会以 141 **无声**退出（本脚本踩过一次：编完就「什么都没发生」）。
    SP="$(find "$BUILD" -path '*/sentencepiece/src/libsentencepiece.a' -print -quit)"
    ONIG="$(find "$BUILD" -path '*onig_sys*/out/libonig.a' -print -quit)"
else
    # 交叉：cargo 只编 rust 静态库（onig_sys 顺带交叉编出 libonig.a），
    # sentencepiece 与 tokenizers_cpp 用交叉 g++ 单独编——上游 CMakeLists 的
    # TOOLCHAIN_DIR 前缀约定是 <target>-gcc（aarch64-unknown-linux-gnu-gcc），
    # 那是 rust 自带链接器的名字，Ubuntu 的交叉 gcc 叫 aarch64-linux-gnu-gcc，
    # 对不上，硬塞会静默退回宿主 cc（编出 x86 目标文件）。
    echo "== rust target $RUST_TARGET"
    rustup target list --installed | grep -qx "$RUST_TARGET" || rustup target add "$RUST_TARGET"

    echo "== cargo build --release --target $RUST_TARGET"
    ( cd "$SRC/rust" && \
      env CARGO_TARGET_DIR="$CARGO_TARGET_DIR_ARG" \
          "CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_LINKER=${CROSS_PREFIX}gcc" \
          "CC_$(echo "$RUST_TARGET" | tr '-' '_')=${CROSS_PREFIX}gcc" \
          "CXX_$(echo "$RUST_TARGET" | tr '-' '_')=${CROSS_PREFIX}g++" \
          "AR_$(echo "$RUST_TARGET" | tr '-' '_')=${CROSS_PREFIX}ar" \
          cargo build --release --target "$RUST_TARGET" )

    TOK_C="$CARGO_TARGET_DIR_ARG/$RUST_TARGET/release/libtokenizers_c.a"
    ONIG="$(find "$CARGO_TARGET_DIR_ARG/$RUST_TARGET/release/build" -path '*onig_sys*/out/libonig.a' -print -quit)"

    echo "== sentencepiece (cross) -> $SPM_BUILD"
    cmake -S "$SRC/sentencepiece" -B "$SPM_BUILD" \
        -DCMAKE_TOOLCHAIN_FILE="$ROOT/tools/cmake-aarch64.cmake" \
        -DCMAKE_BUILD_TYPE=Release \
        -DSPM_ENABLE_SHARED=OFF -DSPM_ENABLE_TCMALLOC=OFF \
        -DSPM_PROTOBUF_PROVIDER=internal -DSPM_ABSL_PROVIDER=module
    cmake --build "$SPM_BUILD" --target sentencepiece-static -j"$JOBS"
    SP="$(find "$SPM_BUILD" -name libsentencepiece.a -print -quit)"

    echo "== tokenizers_cpp (cross)"
    OBJ="$BUILD/obj"
    mkdir -p "$OBJ"
    for f in sentencepiece_tokenizer huggingface_tokenizer rwkv_world_tokenizer; do
        "${CROSS_PREFIX}g++" -std=c++17 -O2 -fPIC -DMLC_ENABLE_SENTENCEPIECE_TOKENIZER \
            -I"$SRC/include" -I"$SRC/sentencepiece/src" -I"$SRC/msgpack/include" \
            -c "$SRC/src/$f.cc" -o "$OBJ/$f.o"
    done
    TOK_CPP="$BUILD/libtokenizers_cpp.a"
    "${CROSS_PREFIX}ar" rcs "$TOK_CPP" "$OBJ"/*.o
fi

for f in "$TOK_C" "$TOK_CPP" "$SP" "$ONIG"; do
    if [ -z "$f" ] || [ ! -f "$f" ]; then
        echo "ERROR: build output not found (TOK_C=$TOK_C TOK_CPP=$TOK_CPP SP=$SP ONIG=$ONIG)" >&2
        exit 1
    fi
done

# 架构自检：.a 里抽一个成员读 ELF，别把 x86 的库装进 aarch64 目录（反之亦然）。
PROBE_DIR="$(mktemp -d)"
trap 'rm -rf "$PROBE_DIR"' EXIT
for f in "$TOK_C" "$TOK_CPP" "$SP" "$ONIG"; do
    ( cd "$PROBE_DIR" && "${CROSS_PREFIX}ar" x "$f" 2>/dev/null ) || true
    member=""
    for m in "$PROBE_DIR"/*.o; do
        [ -e "$m" ] && { member="$m"; break; }
    done
    if [ -n "$member" ]; then
        want="x86-64"
        [ "$ARCH" = "aarch64" ] && want="ARM aarch64"
        desc="$(file -b "$member")"
        case "$desc" in
            *"$want"*) ;;
            *)
                echo "ERROR: $(basename "$f") 的成员不是 $want（$(printf '%.60s' "$desc")）" >&2
                exit 1
                ;;
        esac
    fi
    rm -f "$PROBE_DIR"/*.o
done

echo "== install static libs -> $DEST_LIB"
cp "$TOK_C" "$TOK_CPP" "$SP" "$ONIG" "$DEST_LIB/"
cp "$SRC/include/tokenizers_c.h" "$SRC/include/tokenizers_cpp.h" "$DEST_INC/"
if [ -f "$SRC/LICENSE" ]; then cp "$SRC/LICENSE" "$DEST_LIB/LICENSE"; fi

cat > "$DEST_LIB/SOURCE.txt" <<EOF
tokenizers-cpp
repo: https://github.com/mlc-ai/tokenizers-cpp
commit: $REV
target: $ARCH
built: $(date -u +%Y-%m-%dT%H:%M:%SZ)
host: $(uname -m)
EOF

echo "== done"
ls -lh "$DEST_LIB"/*.a "$DEST_INC"/*.h
