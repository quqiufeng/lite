# lite 交叉编译工具链：x86_64 宿主 → aarch64 目标（盒子 x96 / Armbian trixie）。
#
# 为什么要 sysroot：`aarch64-linux-gnu-gcc` 只提供 libc 与 crt（libc6-dev-arm64-cross），
# cairo/libpng/libjpeg/libwebp/libX11/litehtml 这些一个都没有。目标机的头文件与 .so
# 必须整棵搬来，否则 pkg-config 会安静地命中本机 x86 的那份（-L/usr/lib/x86_64-linux-gnu），
# 链接成功、产物却是坏的 —— 这是交叉编译最典型的「绿着炸」。
#
# sysroot 用环境变量 LITE_SYSROOT 指定（默认 ~/arm64-sysroot），结构照抄目标机：
#   $LITE_SYSROOT/usr/include                      ← 目标机 /usr/include
#   $LITE_SYSROOT/usr/lib/aarch64-linux-gnu        ← 目标机 /usr/lib/aarch64-linux-gnu
#   $LITE_SYSROOT/lib/aarch64-linux-gnu            ← 目标机 /lib/aarch64-linux-gnu（ld.so、libc）
#   $LITE_SYSROOT/opt/litehtml                     ← 目标机 /opt/litehtml（自己编的私有库）
# 生产 sysroot 的办法见 README「交叉编译」：从已装好依赖的目标机 rsync 回来最省事。
#
# 用法（不要直接 cmake，走 tools/cross.sh，它会设好 pkg-config 与 BUILD_DIR）：
#   cmake -S . -B build-arm64 -DCMAKE_TOOLCHAIN_FILE=tools/cmake-aarch64.cmake

set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)

if(DEFINED ENV{LITE_SYSROOT} AND NOT "$ENV{LITE_SYSROOT}" STREQUAL "")
    set(CMAKE_SYSROOT "$ENV{LITE_SYSROOT}")
elseif(DEFINED ENV{HOME})
    set(CMAKE_SYSROOT "$ENV{HOME}/arm64-sysroot")
endif()

if(NOT EXISTS "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu")
    message(FATAL_ERROR
        "LITE_SYSROOT 不可用：'${CMAKE_SYSROOT}' 里没有 usr/lib/aarch64-linux-gnu。\n"
        "先造 sysroot（README「交叉编译」），或 export LITE_SYSROOT=/path/to/sysroot。")
endif()

# 编译基线：glibc 头必须从 sysroot 出，否则产物的 glibc 需求跟着宿主的
# 交叉工具链走（实测 2.39），凭空要求 __isoc23_strtol@GLIBC_2.38 —— 在旧
# 目标机上 dlopen 直接失败。两道闸缺一不可：
#
#   1) --sysroot：CMake 的 CMAKE_SYSROOT 只管 find_*（库/头搜索），不管编译器内建头。
#   2) -isystem $SYSROOT/usr/include：Debian 交叉 gcc 把 -isystem
#      /usr/aarch64-linux-gnu/include 硬编进了 spec，--sysroot 压不住它；命令行
#      上的 -isystem 排在 spec 之前，夺回优先级后 glibc 头才真从 sysroot 出。
#
# 想要「不挑目标机 glibc 版本」，做法就是把 sysroot 换成一棵老基线的树
# （如 bookworm 2.36），而不是静态链 glibc —— .so 插件 dlopen 进同一进程，
# 链两份 libc 必然打架。验证：aarch64-linux-gnu-objdump -T x.so | grep GLIBC_
#
# 还要带上 $SYSROOT/usr/include/aarch64-linux-gnu：Debian 的 multiarch 布局把
# bits/、gnu/、sys/ 这些架构相关头放在这里，只给 usr/include 会解析到 stdio.h
# 却找不到 bits/stdio_lim.h（L_tmpnam 未声明）。
set(_LITE_BASE_INC
    "-isystem ${CMAKE_SYSROOT}/usr/include -isystem ${CMAKE_SYSROOT}/usr/include/aarch64-linux-gnu")
set(CMAKE_C_FLAGS_INIT   "--sysroot=${CMAKE_SYSROOT} ${_LITE_BASE_INC}")
set(CMAKE_CXX_FLAGS_INIT "--sysroot=${CMAKE_SYSROOT} ${_LITE_BASE_INC}")

# 链接侧同理：交叉 gcc 把 /usr/aarch64-linux-gnu/lib 排在 sysroot 之前，
# 于是 -lm 解析到工具链自带的 libm（2.39），fmodf 被记成 GLIBC_2.38。
# 命令行 -L 排在 spec 之前，加这两行才真正用 sysroot 的库。
set(_LITE_BASE_LIB
    "-L${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu -L${CMAKE_SYSROOT}/lib/aarch64-linux-gnu")
set(CMAKE_EXE_LINKER_FLAGS_INIT    "${_LITE_BASE_LIB}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "${_LITE_BASE_LIB}")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "${_LITE_BASE_LIB}")

set(CMAKE_C_COMPILER   aarch64-linux-gnu-gcc)
set(CMAKE_CXX_COMPILER aarch64-linux-gnu-g++)
set(CMAKE_AR           aarch64-linux-gnu-ar CACHE FILEPATH "")
set(CMAKE_RANLIB       aarch64-linux-gnu-ranlib CACHE FILEPATH "")
set(CMAKE_STRIP        aarch64-linux-gnu-strip CACHE FILEPATH "")

# find_* 只许在 sysroot 里找：否则 find_package(X11)、find_library(jansson) 会
# 命中宿主的 x86 库，链接期不报错、运行期在目标机 exec format error。
set(CMAKE_FIND_ROOT_PATH "${CMAKE_SYSROOT}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

# pkg-config 的 .pc 里是目标机的绝对路径（prefix=/usr），靠这个前缀改写到 sysroot 下。
set(ENV{PKG_CONFIG_SYSROOT_DIR} "${CMAKE_SYSROOT}")
set(ENV{PKG_CONFIG_LIBDIR}
    "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/pkgconfig:${CMAKE_SYSROOT}/usr/share/pkgconfig")
