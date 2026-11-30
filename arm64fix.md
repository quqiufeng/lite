# X98H (Armbian arm64) 能力补齐记录

> 目标：为一台全新的 X98H / H616 类 arm64 小盒子，从零补齐 **OCR / ASR / TTS / USB 外设 / adb** 能力。
> 本文所有路径、包名、命令均已在本机实测通过（2026-11-29）。
> 发布到新盒子时，按 **第 1 节顺序执行** 即可复现。
>
> **语音闭环（语音转文本 + 文本转语音）请直接看 §13**，那是 ASR/TTS 双常驻进程的合订本，
> 含协议、编译、systemd unit、验收命令与全部坑点。
>
> **源码已回迁仓库（2026-11-29）**：本文提到的 `asrd/asrctl/rms/onlinetest/ttsd/ocr_simple/ocrd`
> 的 C 源在 `helper/{asrsrc,ttssrc,ocrsrc}/`，`ttscli.py` 在 `helper/ttssrc/`，两个 unit 在
> `helper/units/`（已改成 `%h` 相对 `$HOME`），模型下载脚本在 `helper/scripts/`，
> 一键编译 `./helper/build.sh`（产物落 `$LITE_HOME/bin`）。因此下文出现的 `/root/...` 路径
> 请按 `$HOME`/`$LITE_HOME` 理解；**不要**再从盒子上拷源码，仓库是唯一真源。

---

## 0. 基线环境

| 项 | 值 |
|---|---|
| 板子 | X98H，SoC H616 类 |
| CPU | 4× Cortex-A53（`0xd03`，仅 fp asimd aes sha1 sha2 crc32，**无** asimddp/i8mm/bf16/sve） |
| 内存/磁盘 | 3.9G RAM；swap = **zram 1.5G（zstd）**，见 §6；eMMC 14G，`/` 约 6G 已用 |
| 系统 | Armbian trixie (Debian 13)，kernel 7.2.12 |
| lite 安装根 | `/root/.local/share/lite`（helper/ lua/ lib/ third_party/ models/） |
| lite 配置 | `/root/.config/lite/.env` |

> ⚠️ **没有 asimddp/i8mm**，所以所有推理都跑在纯 NEON 路径上；模型一律选 **int8/量化版** 才快。

---

## 1. apt 安装（48 个包，按时序分组）

```bash
export DEBIAN_FRONTEND=noninteractive
apt-get update

# 1.1 构建工具链 + 调试
apt-get install -y cmake cmake-data gdb git build-essential

# 1.2 OCR 相关
#   tesseract 仅作对比用（PP-OCRv4 已跑通，可跳过；装它只为验证准确率）
#   ⚠️ tesseract-ocr 硬依赖 tesseract-ocr-osd，想省 osd 那 10M 就得整个卸掉
# apt-get install -y tesseract-ocr tesseract-ocr-chi-sim tesseract-ocr-eng
#   ONNX Runtime 开发头文件（注意：1.21 运行时 SIGILL，见 §3.2，实际用 pip wheel 的 1.29）
apt-get install -y libonnxruntime-dev libonnxruntime1.21

# 1.3 摄像头 / USB 外设
apt-get install -y v4l-utils            # 提供 v4l2-ctl，usb.lua 依赖
apt-get install -y adb                   # android-tools，提供 adb 1.0.41
apt-get install -y pulseaudio-utils      # 提供 pactl（无守护进程时仅报错，见 §5）

# 1.4 nginx / openresty（本机已有基座，重建时带上）
apt-get install -y openresty
```

### 1.1 完整包清单（`/var/log/dpkg.log` 今日去重，**含已卸载的 tesseract 系列，仅存档**）

```
adb android-libbase android-libboringssl android-libcutils android-liblog
android-libziparchive android-udev-rules cmake cmake-data fbterm gdb
libbabeltrace1 libcpuinfo0 libdebuginfod1t64 libdebuginfod-common libdnnl3.6
libgif7 libicu76 libjsoncpp26 libleptonica6 libmd4c0 libonnx1t64
libonnxruntime1.21 libonnxruntime-dev libprotobuf32t64 libpthreadpool0
libpulsedsp libpython3.13 libre2-11 librhash1 libsource-highlight4t64
libsource-highlight-common libtesseract5 libuv1t64 libv4l-0t64 libv4l2rds0t64
libv4lconvert0t64 libxnnpack0.20241108 openresty openresty-openssl3
openresty-pcre2 openresty-zlib pulseaudio-utils tesseract-ocr
tesseract-ocr-chi-sim tesseract-ocr-eng tesseract-ocr-osd v4l-utils
```

> 其中 `libonnxruntime1.21` + `libonnxruntime-dev` 最终**不用来运行**（SIGILL），仅保留头文件做编译参考；真跑的是 pip wheel 1.29 版。

---

## 2. 模型下载与落位

全部模型放在 `/root/models/`（软链或复制到 lite 所需位置）。

### 2.1 OCR — PP-OCRv4（ONNX，约 15M）

```
/root/models/ocr/
  ch_PP-OCRv4_det_infer.onnx   4.7M   检测模型  输入 x[-1,3,-1,-1]  输出 sigmoid_0.tmp_0[-1,1,-1,-1]
  ch_PP-OCRv4_rec_infer.onnx   10.9M  识别模型  输出 softmax_11.tmp_0[-1,-1,6625]
  ppocr_keys_v1.txt            26K    字典（6623 条，UTF-8）
```

来源：PaddleOCR 官方推理模型（`ch_PP-OCRv4_det_infer` / `ch_PP-OCRv4_rec_infer`），经 `pdmodel → onnx` 或直接取 ONNX 版。
镜像可用：`hf-mirror.com`、`mirrors.aliyun.com`、`ghfast.top`（github 直连也可）。

**落位**：`ocr.lua` 通过环境变量 `LITE_OCR_MODELS` 找模型目录：
```bash
# ~/.config/lite/.env
LITE_OCR_MODELS=/root/models/ocr
```
> `ocr.lua` 会做尾斜杠归一化，写 `/root/models/ocr` 或带斜杠都行。

### 2.2 ASR — whisper.cpp 模型（229M 合计）

> ⚠️ **已弃用（2026-11-29）**：whisper.cpp 会把任意音频补零到 30 s 再编码，A53 上必然 17–25 s。
> 现役方案是 **SenseVoice 常驻 `asrd`**，见 **§12 / §13**。本节仅作历史存档；
> 新盒子**不必**再下 whisper 模型（省 92M）和编 `whisper-cli`。

```
/root/models/whisper/
  ggml-base-q5_1.bin      60M   base 量化（推荐）
  ggml-tiny-q5_1.bin      32M   tiny 量化（最快，短指令首选）
```
> **只保留 q5_1 量化版**（fp16 的 `ggml-base.bin` 与 `ggml-tiny.bin` 已删，省 180M）。
> `asr.lua` 有量化回退，`model=tiny|base` 自动命中 `ggml-<name>-q5_1.bin`。
> ⚠️ fp16 base 删掉后没有全局兜底了：请求未下载的 `model=small|medium` 会直接报「模型缺失」（可接受，比误用小模型静默降质好）。
> 实测 tiny-q5_1：11s 音频 **10.3s**（4 线程），比 fp16 快一倍。

**下载来源**：`https://huggingface.co/ggerganov/whisper.cpp`（用 `hf-mirror.com` 镜像）。

### 2.3 TTS — 三个引擎（合计 443M）

```
/root/models/piper/                                  121M  piper 老牌，速度快
  zh_CN-huayan-medium.onnx / .onnx.json              中文女声
  en_US-lessac-medium.onnx / .onnx.json              英文

/root/models/sherpa/                                 322M  sherpa-onnx（更自然）
  matcha-icefall-zh-baker/                           88M   Matcha 3步，中文默认（自然+近实时）
  vits-melo-tts-zh_en/                               183M  MeloTTS，像真人播音但 fp32 RTF≈7.2（约7倍实时）
  vocos-22khz-univ.onnx                              52M   声码器（vocos）
```

**落位**：sherpa 二进制在 `/root/.local/share/lite/third_party/sherpa-onnx/sherpa-onnx-offline-tts`。
`tts.lua` 按名字选引擎（`zh-baker` / `zh-melo` / `zh_CN-huayan-medium` / `en_US-lessac-medium`）。

---

## 3. 关键编译产物（本机源码编译）

### 3.1 OCR 引擎 `libocr_simple.so`（144K）

因为本机没有现成的 PP-OCRv4 推理管线，**自己写 C 代码**对接 ONNX Runtime C API。

**源码位置**：`/root/helper/ocrsrc/`
```
ocr_simple.c        15KB   主实现：模型加载/推理/DB 后处理 → libocr_simple.so
ocrd.c              4.0KB  常驻 daemon：unix socket 收路径/回 JSON → /usr/local/bin 外的 lite/bin
bench.c                      基准工具：拆分 measure「创建 1.318s / 运行 3.55s」
stb_image.h         272K   图片解码（单头文件，无需 libpng）
rec.inc                      识别后处理的 include 片段（解码 CTC → 文字）
segment.inc                  检测后处理的 include 片段（DB 连通域 + 行切分）
libocr_simple.so    144K   产物
ocrd                71.9K  产物
bench               70.8K  产物
```
> 调试用的 `mini.c mini2.c d.c d2.c inspect.c tmain.c` 及其二进制已清理（2026-11-29），
> 只保留上面能复现的那几份；`.bak` 也删了。

**核心结构**（`ocr_simple.c`）：
- `ocr_simple_t`：ORT env/session + 字典 `char **chars / nchars / nclass`
- `load_model()` (L86)、`run_model()` (L111)
- `db_postprocess()` (**L143**)：DB 文本检测后处理
  - `box_t {x0,y0,x1,y1,score}`，`cmp_box` 按 `y0/8` 再按 `x0` 排序
  - 8 邻域 flood-fill 连通域 + 行投影切分（**关键**：否则密集段落会并成一整块）
  - `DET_THRESH` / `MAX_BOXES` 阈值
- 对外 API：`ocr_simple_create()` / `ocr_simple_run()` / `ocr_simple_free()` / `ocr_simple_destroy()`

**编译命令**（必须链接 1.29 的 ORT）：
```bash
gcc -O2 -fPIC -shared -I/usr/include/onnxruntime \
    ocr_simple.c -o libocr_simple.so -L/root/lib/ort -lonnxruntime -lm
```

**安装落位**：
```bash
cp libocr_simple.so          /root/.local/share/lite/lib/
cp /root/lib/ort/libonnxruntime.so.1* /root/.local/share/lite/lib/
ln -sf libonnxruntime.so.1 /root/.local/share/lite/lib/libonnxruntime.so
```

### 3.2 ⚠️ ONNX Runtime 版本坑（务必照做）

- Debian 自带的 **`libonnxruntime1.21` 在 `dlopen` 阶段直接 SIGILL**（gdb 确认：`SIGILL in libonnxruntime.so.1.21` from ld.so init）。
- 解决：**改用 pip wheel 里的 1.29.0**：
  ```bash
  pip download onnxruntime==1.29.0 \
      --only-binary=:all: --platform manylinux_2_28_aarch64 \
      --python-version 3.11 -d /tmp/ort
  # 解开 wheel，取 onnxruntime/capi/libonnxruntime.so.1*
  mkdir -p /root/lib/ort && tar xf /tmp/ort/*.whl -C /tmp/ortx
  cp /tmp/ortx/onnxruntime/capi/libonnxruntime.so.1* /root/lib/ort/
  ```
- 编译 `libocr_simple.so` 时 **`-L/root/lib/ort`**，否则 `ldd` 会绑回 1.21（NEEDED `libonnxruntime.so.1.21`）继续 SIGILL。
- 装好后确认：`cat /root/.local/share/lite/lib/ORT_VERSION` → `1.29.0`

### 3.3 ASR 引擎 `whisper-cli`（927K）

> ⚠️ **已弃用**：仅作为 `sv-shim` 的兜底而保留，正常路径不会调用。现役见 §13。

本机无预编译 arm64 版，**源码编译**：
```bash
cd /root/src
tar xf /tmp/wcpp.tar.gz          # 得到 whisper.cpp/
cd whisper.cpp
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j4
# 产物：build/bin/whisper-cli
ln -sf /root/src/whisper.cpp/build/bin/whisper-cli /usr/local/bin/whisper-cli
```
> ⚠️ 不要放 `/tmp` 编译：本机 `/tmp` 是 **tmpfs 2G**，重启/占满会丢源码。

### 3.4 常驻 OCR daemon `ocrd`（71.9K）

**动机**：`ocr` 每次调用都要重新 `ocr_simple_create()`（建 ORT session）= **1.318 s**，
而真正推理只要 3.55 s → 加载占 **27%**，值得常驻。

**协议**（一行请求一行响应，unix socket `/run/ocrd.sock`）：
```
<图片绝对路径>\n   → {"ok":true,"lines":[{"text":"...","score":0.98,"box":[...]}]}\n
PING\n             → PONG\n
QUIT\n             → 退出
```

**源码**：`/root/helper/ocrsrc/ocrd.c`
**编译**：
```bash
gcc -O2 -I/usr/include/onnxruntime /root/helper/ocrsrc/ocrd.c \
    -o /root/.local/share/lite/bin/ocrd \
    -L/root/lib/ort -lonnxruntime -lm
```
**落位**：`/root/.local/share/lite/bin/ocrd`（二进制，非 `/usr/local/bin`，避免污染 PATH）

**systemd 单元** `/etc/systemd/system/ocrd.service`：
```ini
[Unit]
Description=OCR daemon (PP-OCRv4, resident ORT session)
After=local-fs.target

[Service]
Environment=LD_LIBRARY_PATH=/root/.local/share/lite/lib
ExecStart=/root/.local/share/lite/bin/ocrd
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
```
> `LD_LIBRARY_PATH` 必须指向 `lite/lib`（里的 ORT 是 **1.29**），否则会加载系统 1.21 触发 SIGILL。

**客户端**：`ffi/ocr.lua` 的 `daemon_call()`，socket 路径 `LITE_OCR_SOCK`（默认 `/run/ocrd.sock`），
`LITE_OCR_DAEMON=0` 可禁用。daemon 不在时**自动回退**进程内 `libocr_simple.so`（4.87–4.93 s）。
**实测**：走 socket 3.55 s，回退 4.9 s，**省掉 1.3 s**（27%）；RSS 129 MB。

**踩坑**：LuaJIT 里 `connect()` 已被 `core/net.lua:26` 以 `sockaddr_in*` 原型 cdef 死，
`ffi.cast` 函数指针在 lite 进程内仍失败 → 必须用 `pcall(ffi.cdef, ...)` 后取 **独立函数指针**，
或走 `ffi.C.syscall(SYS_connect,...)`。另：LuaJIT 是 5.1，**没有 `<<`**，位运算要写字面量。

---

## 4. 编写的脚本（lite helper）

> 下面是盒子上当时的散件（`asr.lua` / `tts.lua` / `ocrfix.lua` 三个插件）。**仓库已收敛成单插件
> `helper/voice.lua`**（`action=asr|tts|list|fix`，实现下沉 `helper/lib/voice_{asr,tts}.lua`），
> 本节按原样保留作历史对照。

| 文件 | 作用 | 关键点 |
|---|---|---|
| `/root/helper/asr.lua` | 语音转文字（whisper.cpp 包装） | 环境变量 `LITE_WHISPER_BIN`（默认 `~/src/whisper.cpp/build/bin/whisper-cli`）、`LITE_WHISPER_MODEL`（默认 `~/models/whisper`）；**有量化回退**：优先 `ggml-<name>-<quant>.bin`；参数 path/model/lang/threads |
| `/root/helper/tts.lua` | 文本转语音（piper + sherpa 双引擎） | 中文默认 `zh-baker`（Matcha 3步，自然近实时，RTF≈1.0）；`zh-melo` 更像播音但 fp32 RTF≈7.2；英文 `en_US-lessac-medium`；`play=false` 只出 wav |
| `.local/share/lite/lua/ffi/ocr.lua` | PP-OCRv4 FFI 绑定 | 库查找顺序 `/lib/`→`third_party/ocr/lib/`→`/usr/lib`→`/usr/local/lib`；模型走 `LITE_OCR_MODELS`；缺 3 个文件即报错；**新增 `daemon_call()` 优先走 `ocrd` socket**，掉线自动回退进程内 |
| `/root/helper/ocrfix.lua` + `ocrfix.tool.json` | `ocrfix` 工具（729 B） | 在 lite 进程内清掉 `package.loaded['ffi.ocr']` 与 Tools 实例上的 `ocr_module` 句柄，让磁盘上新改的 `ocr.lua` **不重启进程就生效**；改 ocr 绑定后用这个热加载 |
| `.local/share/lite/lua/core/reload.lua` | lite 核心（**改过**） | 重新扫描带进来 `helper/*.lua` 新插件，配合 `ocrfix` 用 |
| `/root/helper/voice/say.lua` | 命令行封一层 `tts.lua`（654B） | `lite-lua say.lua "要说的字" [voice] [volume]`，供守护进程/脚本直接出声；文本也可给 `VOICE_TTS_TEXT` |
| `/root/helper/voice/dvad.lua` | 常驻 VAD 录音机（5.4K，**早期实验，已被 `core.voice` 取代**） | 自读 alsa 帧 → 判静音 → 落 `$VOICE_DIR/log.jsonl` + `latest.txt`；参数 `--dev --model --say`；保留作无 lite 环境下的独立录音 |
| `.local/share/lite/lua/core/voice.lua` | lite 内置语音模式（**改**，18.7K / 19 152B） | `M.cfg`/`M.backend` 后端自动判定、`script()` 生成 `loop.sh`、`flush()`、`M.start/running/stop/poll`；详见 §12/§13 |
| `.local/share/lite/helper/usb.lua` + `lib/usb.lua` | USB 麦克风/音箱/摄像头 | `M.cam()` 优先选 **usb 且非 virtual** 的摄像头，自动跳过 cedrus 硬解码器；`v4l2-ctl --list-devices` 解析 |

> 注意：`write` 工具**拒绝写 workspace 外路径**（如 `/tmp/x.md`），必须在 `/root` 下写。

### 4.1 裸 shell 脚本（不在 lite 里，手动跑）

| 文件 | 作用 | 用法 |
|---|---|---|
| `/root/melo_get.sh` | 拉 `vits-melo-tts-zh_en` 全套（model + lexicon + fst + jieba 词典），源 `hf-mirror.com` | `sh melo_get.sh`，落 `/root/models/sherpa/vits-melo-tts-zh_en/` |
| `/root/matcha_get.sh` | 拉 `matcha-icefall-zh-baker` 全套（`model-steps-3.onnx` + vocos + 词典），源 `hf-mirror.com` | `sh matcha_get.sh`，落 `/root/models/sherpa/matcha-icefall-zh-baker/` |
| `/root/helper/voice/sv-shim` | **冒充 whisper CLI 的垫片**（bash，2.7K） | 收 `-m -f -l -t -ng`，`readlink -f` 后优先 `<wav>.pcm` 直送 `/run/asrd.sock`；asrd 不在则退化到一次性 sherpa；`SHIM_DEBUG=1` 写 `/tmp/shim.log` |
| `/root/helper/units/{asrd,ttsd}.service` | 两个守护的 unit 副本（571B / 608B） | 新盒子直接 `cp` 到 `/etc/systemd/system/`，见 §13.6 |
| `/root/usbwatch.sh` | USB 插拔常驻监视：`dmesg -W` 抓新行 + 每 2s `lsusb`/声卡快照，写 `/root/usbwatch.log` | 排查外设掉线用；**不是服务**，手动 `sh usbwatch.sh &` |

> 两个 `*_get.sh` 吃 `hf-mirror.com`（341 KB/s），要快就走代理直连 HF（5.5–6.5 MB/s）：
> 把 `B=` 换成 `https://huggingface.co/<repo>/resolve/main` 并 `curl -x http://127.0.0.1:7890 -L`。
> **必须带 `-L`**（resolve 接口 302 跳到 CDN）。

> 不属于本项目的：`/root/lite.sh`（lite 自身启动脚本，有 `.bak-1116/.bak-1118/.bak-1212/.orig` 多份备份）、
> `.local/share/lite/lua/tui/{input,loop}.lua`（lite 原版，未改）。

---

## 5. 实现的能力（实测数据）

| 能力 | 工具调用 | 实测性能 | 备注 |
|---|---|---|---|
| **OCR** | `ocr({path="..."})` | **3.9s**/张（1200×478） | PP-OCRv4 + ORT1.29，中文准 |
| OCR 兜底 | ~~`tesseract`~~ | 3.5s～29.6s（波动大） | **已卸载**（PP-OCRv4 够用，且慢一个数量级） |
| **ASR** | `asr({path=..., model="tiny"})` | tiny 15.6s / base 21.7s（11s 音频，4线程） | whisper.cpp，jfk.wav 全对 |
| **TTS** | `tts({text="..."})` | 近实时（zh-baker） | 本机合成，无网络 |
| **拍照** | `usb({action="photo"})` | 78KB/张 @1280×720 | 自动选 `/dev/video1` |
| 录像 | `usb({action="video", seconds=5})` | — | ffmpeg 直采 |
| 录音 | `usb({action="record", seconds=3})` | — | card 4，增益147+AGC |
| 放音 | `usb({action="play"})` / `tts` | — | card 2，PCM 51% |
| **安卓控制** | `adb({action=...})` | adb 1.0.41 | 无设备接入时列表为空属正常 |

### 5.1 硬件设备映射（关键！）

```
摄像头：
  /dev/video0 = cedrus 硬解码器（platform:cedrus，**不是摄像头**，勿用）
  /dev/video1 = 真实 USB 摄像头（Streaming Webcams, USB 1-1.4, MJPEG 最高 2592×1944）
  /dev/video2 = 第二节点（同源）

声卡：
  card 2 = LC2100 USB 声卡        → 放音（PCM 51% / -31dB，已 alsactl store 持久化）
  card 4 = UACDemoV1.0 USB 麦     → 录音（增益147 + AGC on）
  card 1 = HDMI / ahub_plat       → 可选放音
  card 0 = H616 Audio Codec
```

### 5.2 音频持久化

```bash
amixer -c 2 sset PCM 51%        # 放音音量
alsactl store                    # 固化到 /var/lib/alsa/asound.state
# 录音侧
amixer -c 4 sset 'Mic' 147 cap   # 视具体名称
```

---

## 6. 内存加速磁盘：zram swap（1.5G / zstd）

一句话：**把 swap 从 eMMC 搬到内存里，写入前先用 zstd 压缩**——用 CPU 换容量，同时彻底避开廉价 eMMC 的写入磨损。

### 6.1 原理

- zram 是**内存中的块设备**：写进去的页先压缩，再存在 RAM 里。当作 swap 用时，被换出的匿名页不是落到磁盘，而是压缩后留在内存。
- 提供的容量是"账面"的：`disksize` 1.5G 指**未压缩**大小，实际占用物理内存 ≈ 压缩后大小。文本/堆数据常见 2~3:1，所以 1.5G 的 zram 通常只吃 500~700M 物理内存。
- 代价是 CPU：每次换出要 zstd 压缩、换入要解压。A53 上单核几百 MB/s 量级，比 eMMC 的随机 4K 快一个数量级以上。
- 为什么不用 eMMC swap：这台是 14G 廉价 eMMC，swap 会产生持续的小随机写 + 写放大，**磨损和延迟双输**。zram 无介质磨损。
- 与 tmpfs 的相互作用（重要）：`/tmp` 是 2G tmpfs，占 RAM 且**不可换出**。开大编译/多模型并发时，真正留给进程的余量 = RAM − tmpfs 已用，zram 只能兜住可换出的匿名页。

### 6.2 为什么不直接用 zram-generator

- 装了 `systemd-zram-generator 1.2.1`，但 `systemd-zram-generator --setup-device` 在**任何**尺寸下都报 `ENOMEM` 失败（7.2.12-x98 的 zram 初始化路径问题，不是尺寸问题）。
- 内核本身也挑尺寸：`zram-size = 2G` → `ENOMEM`；1G / 1.5G / 1.75G 可以。
- 结论：**放弃 generator，手写 oneshot unit 直接写 sysfs**，行为完全可控、可幂等重入。
- 现状：`/etc/systemd/zram-generator.conf` 已不存在；`systemd-zram-generator` 包仍在，但不参与启动。

### 6.3 单位坑（务必注意）

`disksize` / `zram-size` 给**裸数字会被当成字节**：

```bash
echo 2048 > /sys/block/zram0/disksize   # ❌ 2KB 的 zram，等于废掉
echo $((1536*1024*1024)) > ...          # ✅ 脚本里用算式
# 或在配置里写 1.5G
```

### 6.4 落地配置

`/etc/systemd/system/zram-swap.service`（enabled + active，RSS 可忽略）：

```ini
[Unit]
Description=zram swap (1.5G, zstd)
DefaultDependencies=no
After=local-fs.target
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram || true; \
  swapoff /dev/zram0 2>/dev/null || true; \
  [ -e /sys/block/zram0/disksize ] || exit 1; \
  echo 1 > /sys/block/zram0/reset 2>/dev/null || true; \
  echo $((1536*1024*1024)) > /sys/block/zram0/disksize; \
  echo zstd > /sys/block/zram0/comp_algorithm 2>/dev/null || true; \
  mkswap /dev/zram0 >/dev/null; \
  swapon -p 100 /dev/zram0'
ExecStop=/bin/sh -c 'swapoff /dev/zram0 2>/dev/null; echo 1 > /sys/block/zram0/reset 2>/dev/null; true'

[Install]
WantedBy=swap.target
```

每一条都有原因，照抄即可：

| 写法 | 为什么 |
|---|---|
| `Before=swap.target` + `WantedBy=swap.target` | 赶在 swap 激活前把设备建好 |
| `swapoff` → `reset` → 重设 | 直接 `reset` 会 `Device or resource busy`（踩过），必须先换出 |
| `comp_algorithm` 在 `mkswap` **之前** | 设备一旦初始化就报 `Can't change algorithm for initialized device`（dmesg 实测） |
| `swapon -p 100` | 优先级压过任何磁盘 swap，以后再加 eMMC swap 也只会在 zram 写满后才轮到 |
| `ExecStop` 负责 swapoff + reset | 让 `systemctl restart` 干净重来，不会残留脏记账 |

### 6.5 验收

```bash
zramctl                       # 期望：zram0  zstd  1.5G  [SWAP]
cat /proc/swaps               # 期望：/dev/zram0  partition  1572860  100
systemctl is-enabled zram-swap; systemctl is-active zram-swap   # enabled / active
grep -E 'swaptotal|swapfree' /proc/meminfo                      # SwapTotal ≈ 1535 MB
dmesg | grep -i 'Adding.*swap'                                  # 期望：Adding 1572860k ... Priority:100
```

### 6.6 实测数据 + 一个反直觉的坑

压测方法：Python 造 2400/3300 MB"文本型可压缩"堆，逐页触碰强制占物理内存，同时读 `/sys/block/zram0/mm_stat` 与 `/proc/meminfo`。

| 场景 | 结果 |
|---|---|
| 分配 2400 MB | 占用中 `MemAvailable` 仍剩 739 MB → **全在 RAM，没触发换出** |
| 分配 3300 MB | `MemAvailable` 降到 143 MB，**无 OOM**，进程正常走完并释放 |
| 释放后 | 可用回到 3197 MB，系统无残留 |

**坑：这套内核的 swap/zram 计数器不可信。**

- `/sys/block/zram0/mm_stat` 常年固定 `4096 59 20480`（4 KB 原始 / 59 B 压缩），完全不随实际使用变化；
- `/sys/block/zram0/stat` 累计写入只有约 1.3 MB；
- 而 `/proc/meminfo` 同时报 swap 已用几百 MB，甚至出现 `SwapCached 2.0G > SwapTotal 1.5G` 的荒谬值（`0 pages swapped in/out` 也对不上）。

所以：

- **判断 zram 是否正常工作，只看** `zramctl` 的 `DISKSIZE / ALGORITHM / [SWAP]` 三列 + `dmesg` 的 `Adding ... Priority:100`，**不要用压缩比或 `mm_stat` 自证**。
- 记账被写脏时可以 `systemctl restart zram-swap.service` 归零（本次实测：脏值 296 MB → 重启后 0，`SwapCached` 也是 0）。
- 早期一次 `touch 3.0G` 压测曾看到 swap 记账 1197 MB、无 OOM、系统仍可响应——功能上成立，但那组数字同样受上面记账 bug 影响，仅作"没被 OOM 打死"的定性证据。
- 服务必须在**开机早期一次成型**：如果先 swapon 过又被 restart，中间态会留下脏记账（本次就踩到，dmesg 里能看到连续两次 capacity change / 两次 Adding swap）。

---

## 7. 已知限制 / 坑

1. **无 PulseAudio/PipeWire 守护进程**：`pactl` 已装但报 `Connection refused`。→ `usb` 工具的 `volume`/`default` 两个 action 不可用，**调音量一律用 `amixer -c N`**。纯 ALSA 路线，对这台机器反而最轻。
2. **swap 是 zram（1.5G zstd），不是磁盘 swap**：见 §6。它能兜住短时峰值，但**不是无限内存**——1.5G 账面容量按 2~3:1 压缩只值 500~700M 物理内存，大模型推理仍要控制并发。另注意 `/tmp` 是 tmpfs 2G，不可换出，会先吃掉 RAM。
3. **`/tmp` 是 tmpfs 2G**：编译产物、临时源码都别放 `/tmp`，重启即丢（本机踩过，whisper.cpp 源码曾消失）。
4. **GPU (panfrost) 不可用**：kernel 报 `JOB_BUS_FAULT`，所有推理走 CPU。
5. **无 asimddp/i8mm**：只能跑 int8 量化的 NEON 路径，别指望 fp16 加速。
6. **whisper 只剩 q5_1**：fp16 的 `ggml-base.bin`/`ggml-tiny.bin` 已删；靠 `asr.lua` 的 quant 回退工作，别手动写成 `model="tiny.bin"`。
7. **tesseract 已卸载**：`tesseract-ocr` 硬依赖 `tesseract-ocr-osd`，卸 osd 会连带卸主包。要恢复就重新 `apt-get install -y tesseract-ocr tesseract-ocr-chi-sim tesseract-ocr-eng`（会连 osd 一起装回）。

---

## 8. 一键复现清单（新盒子照抄）

```bash
# ── ① 系统依赖 ──
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y cmake gdb v4l-utils adb pulseaudio-utils \
                   libonnxruntime-dev

# ── ② OCR 模型 ──
mkdir -p /root/models/ocr
# 放入 ch_PP-OCRv4_det_infer.onnx / ch_PP-OCRv4_rec_infer.onnx / ppocr_keys_v1.txt

# ── ③ ONNX Runtime 1.29（别用 apt 的 1.21，会 SIGILL）──
mkdir -p /root/lib/ort
# 从 pip wheel onnxruntime-1.29.0-...-aarch64 取 libonnxruntime.so.1*
cp libonnxruntime.so.1* /root/lib/ort/

# ── ④ 编译 OCR 引擎 ──
cd /root/helper/ocrsrc
gcc -O2 -fPIC -shared -I/usr/include/onnxruntime \
    ocr_simple.c -o libocr_simple.so -L/root/lib/ort -lonnxruntime -lm
cp libocr_simple.so /root/.local/share/lite/lib/
cp /root/lib/ort/libonnxruntime.so.1* /root/.local/share/lite/lib/
ln -sf libonnxruntime.so.1 /root/.local/share/lite/lib/libonnxruntime.so

# ── ⑤ whisper.cpp（⚠️ 可选，已弃用；只有想留兜底才编，见 §13）──
cd /root/src && tar xf wcpp.tar.gz && cd whisper.cpp
cmake -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j4
ln -sf /root/src/whisper.cpp/build/bin/whisper-cli /usr/local/bin/whisper-cli

# ── ⑥ whisper 模型（⚠️ 可选，已弃用；新盒子跳过，改下 §13 的 SenseVoice）──
mkdir -p /root/models/whisper
# 放 ggml-base-q5_1.bin / ggml-tiny-q5_1.bin（只要量化版，fp16 没必要）

# ── ⑦ TTS 模型 ──
# /root/models/piper/  : zh_CN-huayan-medium, en_US-lessac-medium
# /root/models/sherpa/ : matcha-icefall-zh-baker, vits-melo-tts-zh_en, vocos-22khz-univ.onnx
# sherpa 二进制：third_party/sherpa-onnx/sherpa-onnx-offline-tts

# ── ⑧ lite 配置 ──
cat >> /root/.config/lite/.env <<'EOF'
LITE_OCR_MODELS=/root/models/ocr
EOF

# ── ⑨ 音频固化 ──
amixer -c 2 sset PCM 51% && alsactl store

# ── ⑩ 内存加速磁盘：zram swap 1.5G（详见 §6）──
# 需 root；不要用 systemd-zram-generator（该内核任何尺寸都 ENOMEM）
cat > /etc/systemd/system/zram-swap.service <<'EOF2'
[Unit]
Description=zram swap (1.5G, zstd)
DefaultDependencies=no
After=local-fs.target
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram || true; \
  swapoff /dev/zram0 2>/dev/null || true; \
  [ -e /sys/block/zram0/disksize ] || exit 1; \
  echo 1 > /sys/block/zram0/reset 2>/dev/null || true; \
  echo $((1536*1024*1024)) > /sys/block/zram0/disksize; \
  echo zstd > /sys/block/zram0/comp_algorithm 2>/dev/null || true; \
  mkswap /dev/zram0 >/dev/null; \
  swapon -p 100 /dev/zram0'
ExecStop=/bin/sh -c 'swapoff /dev/zram0 2>/dev/null; echo 1 > /sys/block/zram0/reset 2>/dev/null; true'

[Install]
WantedBy=swap.target
EOF2
systemctl daemon-reload && systemctl enable --now zram-swap.service
zramctl                       # 期望：zram0  zstd  1.5G  [SWAP]

# ── ⑪ 验收 ──
ocr({path="/root/t.png"})                    # 应 3~4s 出中文
asr({path="samples/jfk.wav", model="tiny"})  # 应 15s 出 JFK 文字
usb({action="photo"})                        # 应落到 /dev/video1
adb devices                                  # 应正常启动 daemon
```

---

## 9. 时间线（今天做了什么）

| 时间 | 事件 |
|---|---|
| 11:xx | 探测硬件：CPU 特性、GPU、摄像头、声卡、GPIB |
| 12:36 | PP-OCRv4 模型落位 `/root/models/ocr/` |
| 12:38 | whisper base 模型下载 |
| 12:39–12:42 | whisper.cpp 编译（cmake + ggml 库） |
| 12:52 | ORT 1.29 pip wheel 落位 `/root/lib/ort/` |
| 13:28 | `libocr_simple.so` 编译成功并安装 |
| 13:58 | whisper 量化模型（base-q5_1 / tiny-q5_1）下载 |
| 14:03 | `asr.lua` 定稿 |
| 15:09 | `tts.lua` 定稿（piper + sherpa 双引擎） |
| 15:30 | apt 补齐 v4l-utils / adb / pulseaudio-utils，whisper-cli 软链 |
| 15:34 | 全量验收通过，工具链无缺口 |
| 15:4x | 加 zram swap 1.5G/zstd（放弃 zram-generator，手写 unit）；压测无 OOM |
| 15:5x | 核实该内核 zram/mm_stat 与 swap 记账不可信，文档记录验收改用 zramctl+dmesg |

---
| 16:00 | 清理：删已装 openresty 四包 + apt 缓存 48 个 deb，释放 143 MB（5.8G 用 / 8.0G 可用） |
| 16:01 | 补录文档缺口：新增 §3.4 ocrd daemon、§4.1 shell 脚本、§10 文件清单；修正 §3.1 源码列表（删掉的调试探针） |

---

## 10. 附：文件清单（新盒子照这张表摆位）

### 10.1 我写的代码 / 脚本

| 路径 | 大小 | 类型 | 说明 |
|---|---|---|---|
| `/root/helper/ocrsrc/ocr_simple.c` | 15K | C | OCR 引擎主实现 → `libocr_simple.so` |
| `/root/helper/ocrsrc/ocrd.c` | 4.0K | C | 常驻 OCR daemon → `ocrd` |
| `/root/helper/ocrsrc/bench.c` | — | C | 加载/推理耗时拆分基准 |
| `/root/helper/ocrsrc/segment.inc` | — | C | DB 检测后处理片段 |
| `/root/helper/ocrsrc/rec.inc` | — | C | CTC 识别后处理片段 |
| `/root/helper/ocrsrc/stb_image.h` | 272K | 头 | 图片解码（无 libpng 依赖） |
| `/root/helper/tts.lua` | 13.1K | Lua | TTS 工具（piper + sherpa） |
| `/root/helper/asr.lua` | 6.5K | Lua | ASR 工具（whisper.cpp） |
| `/root/helper/ocrfix.lua` | 729B | Lua | 热加载 ocr 模块 |
| `/root/helper/ocrfix.tool.json` | 226B | JSON | `ocrfix` 工具 schema |
| `.local/share/lite/lua/ffi/ocr.lua` | 14.7K | Lua | OCR FFI + daemon 客户端（**改**） |
| `.local/share/lite/lua/core/reload.lua` | — | Lua | 插件重扫（**改**） |
| `/root/melo_get.sh` | — | sh | 拉 melo 模型 |
| `/root/matcha_get.sh` | — | sh | 拉 matcha 模型 |
| `/root/usbwatch.sh` | — | sh | USB 插拔监视 |
| `/etc/systemd/system/ocrd.service` | 见 `helper/units/ocrd.service` | unit | OCR daemon 服务（已回签仓库，`%h` 版） |
| `/etc/systemd/system/zram-swap.service` | 671B | unit | zram swap（手写，不用 generator） |
| `/etc/systemd/zram-generator.conf` | — | conf | 存档，generator 未启用 |
| `/root/helper/ocrsrc/{d,d2,mini,mini2,tmain,inspect,newdb}.c` | 各 <2K | C | **调试残留**（dlopen 探针 / ORT 冒烟 / 符号探针），不参与构建，可删 |
| `/root/helper/ocrsrc/{bench,ocrd}` | 70.8K / 71.9K | 二进制 | `bench.c`、`ocrd.c` 的编译产物（`bin/ocrd` 才是装好的那份） |

### 10.2 编译产物落位

```
/root/.local/share/lite/lib/libocr_simple.so   144.8K
/root/.local/share/lite/lib/libonnxruntime.so.1*  ← ORT 1.29（COPY，不是 apt 的 1.21）
/root/.local/share/lite/lib/libonnxruntime.so   → 软链
/root/.local/share/lite/bin/ocrd                71.9K
/root/src/whisper.cpp/build/bin/whisper-cli     927K
/usr/local/bin/whisper-cli                      → 软链
```

### 10.3 目录（本机新建）

```
/root/helper/ocrsrc/            C 源码 + 产物
/root/lib/ort/                  ORT 1.29 原始 .so（pip wheel 里抠出来的）
/root/models/{ocr,whisper,piper,sherpa}/
/root/src/whisper.cpp/          whisper.cpp 源码（**不放 /tmp**）
/root/.local/share/lite/bin/    ocrd
/root/.local/share/lite/lib/    OCR + ORT 运行库
```

> `.local/share/lite/models/ocr` 是 **软链** → `/root/models/ocr`（模型只存一份）。

### 10.4 不归本项目（别误删）

`/root/lite.sh`（+ `.bak-1116/.bak-1118/.bak-1212/.orig`）、`/root/deb/dl.log`、
`.local/share/lite/lua/tui/{input,loop}.lua`、`/root/whisper-svc/`、`/root/.android/`、
`/root/or-deb/`（已清空，可删）、`/root/.cache/Microsoft/`（adb 生成）。

---

## 11. 常驻 TTS 服务 ttsd（把 18s 降到 ~2s）

### 问题
`sherpa-onnx-offline-tts` 每次调用都要**重新初始化 ONNX Runtime + 解析 lexicon**：
- 1 字：17.6s；6 字：18.4s；24 字：22.1s
- 热缓存下重跑仍是 17.9s → **不是磁盘 IO，是 ONNX 会话初始化**
- 推算：单次加载 ≈ 17.5s，纯推理仅 ≈ **197ms/字**

### 方案
官方 `sherpa-onnx-offline-websocket-server` 只支持 ASR，不支持 TTS；
改用 **C API `SherpaOnnxCreateOfflineTts`** 写常驻 unix socket 服务，模型只加载一次。

### 文件摆位
| 文件 | 说明 |
|---|---|
| `/root/helper/ttssrc/ttsd.c` | daemon 源码（协议：一行文本 → 一行 JSON） |
| `/root/helper/ttssrc/c-api.h` | sherpa-onnx v2.0.3 C API 头 |
| `/root/helper/ttssrc/ttscli.py` | python3 客户端（避免 LuaJIT cdef connect 冲突） |
| `/root/.local/share/lite/bin/ttsd` | 编译产物（72KB） |
| `/root/.local/share/lite/lib/sherpa/` | `libsherpa-onnx-c-api.so` + 独立 `libonnxruntime.so`（**隔离，勿覆盖 OCR 用的那个**） |
| `/etc/systemd/system/ttsd.service` | 开机自启，Restart=always，RSS 190MB |

### 编译
```bash
S=/tmp/sherpa-onnx-v2.0.3-linux-aarch64-shared-cpu/lib
DST=/root/.local/share/lite/lib/sherpa
mkdir -p $DST; cp $S/libonnxruntime.so $S/libsherpa-onnx-c-api.so $S/libsherpa-onnx-cxx-api.so $DST/
cd /root/helper/ttssrc
gcc -O2 -o /root/.local/share/lite/bin/ttsd ttsd.c -I$DST -L$DST \
    -lsherpa-onnx-c-api -lonnxruntime -Wl,-rpath,$DST -lm
```
（下载：`sherpa-onnx-v2.0.3-linux-aarch64-shared-cpu.tar.bz2`，走代理 29MB）

### 实测（daemon 已就绪，纯推理）
| 文本 | 耗时 |
|---|---|
| 你好（2字） | 1.1s |
| 现在测试一下（6字） | 1.8s |
| 24字长句 | 5.1s |
| 端到端经 tts 工具「你好，我是小助手」 | **2.3s**（原 18s） |

### tts.lua 接入
`synth_sherpa()` 里 `kind=="matcha"` 先走 `synth_daemon()`（python3 客户端 /run/ttsd.sock），
失败自动回退原二进制。环境变量：`LITE_TTSD=0` 关闭、`LITE_TTSD_SOCK` 改 socket 路径。

### 坑
- `pkill -f 'lite/bin/ttsd'` 会匹配到自己的 shell → 用 `pkill -x ttsd`
- sherpa 自带 `libonnxruntime.so`(34MB) 与 OCR 的 `libonnxruntime.so.1` 必须分开目录

## 十二、语音转文本：从 25s 到 4.8s（whisper → SenseVoice）

### 12.1 结论速查
| 环节 | 旧（whisper.cpp） | 新（SenseVoice + 常驻） |
|---|---|---|
| 模型加载 | 每个进程 12–15 s | 0（`asrd` 常驻，开机加载一次） |
| 单次识别 4.2 s 音频 | 17 s（tiny）/ 25 s（base） | 3.3 s（RTF 0.78） |
| 说完到出字（端到端） | **23–25 s** | **4.8 s**（见 §12.7 抢跑） |

根源：whisper.cpp **把任意长度音频补零到 30 s** 再编码，1 秒的话也要付 30 秒的算力；
A53 上 base 模型直接 25 s。所以 whisper 这条路在弱 CPU 上没救，**必须换非自回归模型**。

### 12.2 组件布局
| 路径 | 作用 |
|---|---|
| `/root/models/sensevoice/model.int8.onnx` (239 MB) | ASR 模型，**int8 比 fp32 快**（RTF 0.78 vs 1.09，fp32 还吐空串） |
| `/root/helper/asrsrc/asrd.c` → `/root/.local/share/lite/bin/asrd` | 常驻 ASR 守护，unix socket `/run/asrd.sock`，收一行路径回一行 JSON |
| `/root/helper/voice/sv-shim` | 伪装成 whisper CLI 的垫片，被 `core/voice.lua` 调用，转发给 asrd，失败才回退老二进制 |
| `/root/.local/share/lite/lib/sherpa/` | sherpa-onnx **2.0.3** 官方 aarch64 预编译包（含 ORT **1.28.2**），**独立目录**，不碰 OCR 的 `lib/`；详见 §17.1 |
| `/etc/systemd/system/asrd.service` | `LD_LIBRARY_PATH=…/lib/sherpa`，线程 2，RSS 309 MB |

编译（关键：`-lm` 不能少，否则 `sqrt` 链接失败会把旧二进制删掉）：
```bash
cd /root/helper/asrsrc
cc -O2 -o /root/.local/share/lite/bin/asrd asrd.c -I/root/helper/ttssrc \
   -L/root/.local/share/lite/lib/sherpa -lsherpa-onnx-c-api -lonnxruntime -lm
systemctl restart asrd && journalctl -u asrd -n 2 -o cat   # 看 load=xxxxx ms
```

### 12.3 四个加速点（都实测过）
1. **常驻进程**：加载 11.6 s 只付一次。socket 协议（一行路径 → 一行 JSON）比每次 fork 快得多。
2. **跳过 wav 转码**：`sv-shim` 优先找同名 `.pcm`，asrd 直接吃裸 s16le 16k 单声道；
   `voice.lua` 生成的后端若为 `sensevoice`，`flush()` 连 ffmpeg 都不起（省 0.4 s + 一次进程）。
3. **掐首尾静音**（`trim_silence()`，20 ms 窗，RMS 阈值 0.006≈−44 dBFS，前后各留 100 ms）：
   分段器收尾必然带 1.5 s 尾静音，不掐就是白算 1.5 s×RTF。实测 5.66 s 段 **4465 → 3307 ms**。
4. **2 线程最优**：1 线程 23.9 s、2 线程 18.6 s、4 线程 18.2 s（含加载）→ 4 线程白给还抢 CPU。

### 12.4 配置（`/root/.config/lite/.env`）
```
SENSEVOICE_BIN=/root/helper/voice/sv-shim
SENSEVOICE_MODEL=/root/models/sensevoice/model.int8.onnx
SENSEVOICE_THREADS=2
LITE_VOICE_BACKEND=sensevoice
LITE_VOICE_FMT=alsa
LITE_VOICE_MIC=plughw:4,0        # card4 UACDemoV1.0，唯一的麦
LITE_VOICE_GATE=-36
LITE_VOICE_TAIL=1.5
LITE_VOICE_MIN=1.5
```

### 12.5 踩过的坑
- `SherpaOnnxReadWave(wav,&n,&sr)` **编译不过**：新 API 返回 `const SherpaOnnxWave *`，用完要 `SherpaOnnxFreeWave()`。
- `sherpa-onnx-offline-websocket-server` **只支持 ASR**，matcha/piper 的 TTS 参数一个都没有 → TTS 得自己写守护（见 §11）。
- 垫片里**必须 `readlink -f`** 拿绝对路径：`core/voice.lua` 传的是相对文件名，改了工作目录就 `read_wave_failed`，
  然后静默回退到 15 s 的老二进制——日志里只写 `reply={"ok":0,...}`，不看日志根本发现不了。
- 用 `pkill -x asrd`，别用 `pkill -f`（会匹配到自己这条 shell）。
- `lite-rms`（C 版，70728 B）：每帧 RMS 从 `od|awk` 的 29 ms 降到 5 ms，`voice.lua` 已自动优先使用。

### 12.6 听感/延迟验收脚本
```bash
# 垫片单次（模型常驻时）
time /root/helper/voice/sv-shim -m /root/models/sensevoice/model.int8.onnx -f /tmp/x.pcm -l zh -t 2 -ng
# 直达守护
printf '/tmp/x.pcm\n' | python3 -c "import socket;s=socket.socket(socket.AF_UNIX);s.connect('/run/asrd.sock');s.sendall(b'/tmp/x.pcm\n');print(s.makefile().readline())"
```

### 12.7 抢跑（speculative ASR）：再省 1.5 s
分段器为了确认"话真的说完了"要等 `TAIL=3` 帧静音（1.5 s），这 1.5 s 是纯人为延迟。
改成**静音第一帧（0.5 s）就把当前快照丢给 asrd 先算**：

- 快照时记下已收到的**语音帧数** `sf` 写进 `spec.n`；
- 说完确认时（`sil>=TAIL`）若 `spec.n == sf`（之后没有新的语音帧）→ 直接用抢跑结果，
  `flush()` 连新进程都不用起；说话若续上了 `sf` 会变 → 丢弃快照走正常路径。
- **asrd 单连接串行**，所以同时只允许一个抢跑在飞（`kill -0 $spid` 挡住第二个），
  否则两个请求在守护里排队，反而比不抢跑还慢。
- 新一轮说话开始时 `rm -f spec.out spec.n spec.pcm`，避免上一句的残渣被复用。

实测（同一段 4.16 s 语音，说完 → 文字出现）：
| 版本 | 说完到出字 | 起播到出字（含 4.16s 播放） |
|---|---|---|
| whisper base（原始） | 18.3 s（+ 等 TAIL） | 23.9 s |
| SenseVoice 常驻 | 7.1 s | 11.4 s |
| + 掐首尾静音 | 7.1 s（省在 ASR 内部 1.16 s） | 11.4 s |
| + 抢跑 | **4.8 s** | **9.3 s** |

一句话：**25 s → 9 s，其中"说完到出字"4.8 s**。理论下限 ≈ TAIL 一帧 0.5 s + ASR 3.3 s = 3.8 s。

---

## 十三、语音闭环新方案总览（ASR + TTS 双常驻进程）

> 本节是 §11（TTS）与 §12（ASR）的合订本，**新盒子只看这一节就能把语音闭环跑起来**。
> 两条链路的核心思想完全相同：**模型加载一次，之后只走 socket**。

### 13.1 为什么必须常驻
弱 CPU（4×A53，无 asimddp）上，sherpa-onnx 的瓶颈**不在推理而在 ONNX 会话初始化**：

| 动作 | 每次起进程（旧） | 常驻（新） |
|---|---|---|
| ASR 加载 SenseVoice int8 | 11.6 s | 0（开机一次） |
| TTS 加载 matcha zh-baker + vocos | 16.7 s | 0（开机一次） |
| ASR 纯推理（4.16 s 音频） | 3.3 s | 3.3 s |
| TTS 纯合成（6 字） | 1.8 s | 1.8 s |
| **语音说完 → 出文字** | **23–25 s** | **4.8 s** |
| **点 tts 工具 → 出声** | **18 s** | **2.3 s** |

结论：这类盒子上**任何"每次 fork 一个 CLI"的语音方案都不可用**，与模型大小关系不大，与"加载次数"关系最大。

### 13.2 两条链路的形状

```
【语音转文本】
 麦 card4 (UACDemoV1.0, plughw:4,0)
   └─ffmpeg -f alsa──> loop.sh 采集分段（0.5s 帧 / RMS 门限 -36dB）
        ├─ 抢跑：静音第一帧就把快照送 asrd
        └─ 确认说完（TAIL=3 帧）→ flush
              └─ sv-shim（伪装成 whisper CLI）──> asrd  /run/asrd.sock
                    └─ {"ok":1,"text":"…","ms":3307} ──> inbox.txt
                          └─ lite poll() → 转写文字进输入框

【文本转语音】
 文本 / 回复
   └─ helper/tts.lua  synth_sherpa()
        └─ python3 ttscli.py /run/ttsd.sock <文本> <speed> <out.wav>
              └─ ttsd 合成 16-bit 单声道 wav ──> aplay -D plughw:2,0
                    （播放期间临时存/改/恢复 PCM 音量，绝不写死混音器）
```

### 13.3 两个守护对照

| | `asrd`（语音转文本） | `ttsd`（文本转语音） |
|---|---|---|
| 模型 | SenseVoice `model.int8.onnx`（239 MB） | matcha-icefall-zh-baker step-3 + vocos 22k |
| 二进制 | `/root/.local/share/lite/bin/asrd`（**73 432 B**，含在线通道） | `…/bin/ttsd`（72 304 B） |
| socket | `/run/asrd.sock` | `/run/ttsd.sock` |
| 线程 | 2（实测 4 线程无收益还抢 CPU） | 4 |
| 加载耗时 | 11 554 ms | 16 732 ms |
| RSS | ≈342 MB | ≈204 MB |
| unit | `/etc/systemd/system/asrd.service` | `/etc/systemd/system/ttsd.service` |
| 共同点 | `Restart=always`、`Nice=-5`、开机自启、只加载一次 | 同左 |

内存代价合计 ≈ **546 MB / 3.8 G**，换来两条链路各去掉 12–17 s 的固定开销。

### 13.4 协议：一行进，一行 JSON 出（都用 unix socket + `\n` 分帧）

**asrd**
```bash
printf '/tmp/x.pcm\n' | python3 -c "import socket;s=socket.socket(socket.AF_UNIX);s.connect('/run/asrd.sock');s.sendall(b'/tmp/x.pcm\n');print(s.makefile().readline())"
# → {"ok":1,"text":"请帮我记一下，明天下午3点开项目评审会。","ms":3307}
```
- 入参只有**文件路径**：`.pcm` = 裸 s16le / 16 kHz / 单声道（最优，免转码）；`.wav` 也可。
- 失败返回 `{"ok":0,"err":"read_wave_failed"}` —— **看到这个就说明路径解析错了**（见 13.7 坑②）。

**ttsd**
```bash
python3 /root/helper/ttssrc/ttscli.py /run/ttsd.sock "你好，我是小助手" 1.0 /tmp/out.wav
# 服务端行格式：可选前缀 SPD=1.200\t + 文本；回 JSON（含临时 wav 路径），由客户端搬走
```
- 语速只在不等于 1.0 时才带前缀，避免解析歧义。
- 客户端用 python3 而不是 LuaJIT 直连，是为了避开 lite 进程里 cdef/socket 的状态冲突。

### 13.5 文件摆位（新增部分）

| 路径 | 说明 |
|---|---|
| `/root/helper/asrsrc/asrd.c` | ASR 守护源码（含 `trim_silence()` 掐首尾静音） |
| `/root/helper/asrsrc/rms.c` → `bin/lite-rms` | 单帧 RMS（70 728 B），替代 `od\|awk` |
| `/root/helper/voice/sv-shim` | whisper CLI 形状的垫片，转发 asrd；失败回退老二进制 |
| `/root/helper/ttssrc/{ttsd.c,ttscli.py,c-api.h}` | TTS 守护与客户端 |
| `/root/.local/share/lite/lib/sherpa/` | `libonnxruntime.so` + `libsherpa-onnx-{c,cxx}-api.so`，**与 OCR 的 onnxruntime 分目录隔离** |
| `/root/models/sensevoice/{model.int8.onnx,tokens.txt}` | ASR 模型（`model.onnx` 906 MB 是 fp32，**别用**，慢且吐空串） |
| `/root/.local/share/lite/lua/core/voice.lua` | 分段器脚本生成 + poll；已接入后端变量/抢跑/`lite-rms` |
| `/root/helper/tts.lua` | `synth_daemon()` 走 ttsd，`LITE_TTSD=0` 可关 |

### 13.6 从零重建（编译 + 开机自启）

```bash
# ① sherpa 运行时（一次，两个守护共用）
S=/tmp/sherpa-onnx-v2.0.3-linux-aarch64-shared-cpu/lib
DST=/root/.local/share/lite/lib/sherpa
mkdir -p $DST && cp $S/libonnxruntime.so $S/libsherpa-onnx-{c,cxx}-api.so $DST/

# ② asrd（-lm 不能省！缺了会先删旧二进制再链接失败，服务直接挂）
cd /root/helper/asrsrc
cc -O2 -o /root/.local/share/lite/bin/asrd asrd.c -I/root/helper/ttssrc \
   -L$DST -lsherpa-onnx-c-api -lonnxruntime -lm -Wl,-rpath,$DST

# ③ ttsd
cd /root/helper/ttssrc
gcc -O2 -o /root/.local/share/lite/bin/ttsd ttsd.c -I$DST -L$DST \
    -lsherpa-onnx-c-api -lonnxruntime -lm -Wl,-rpath,$DST

# ④ 开机自启
cp /root/helper/units/{asrd,ttsd}.service /etc/systemd/system/   # 内容见 13.3 对应 unit
systemctl daemon-reload && systemctl enable --now asrd ttsd
```

### 13.7 验收（三步，缺一不可）

> ⚠️ 别用 `[ -S /run/asrd.sock ]` 判断就绪 —— 停服不删 socket 文件，永远是假阳性。
> **就绪判定与日常启动/停止/排错见 §15.2、§15.3。**


```bash
systemctl is-active asrd ttsd                                  # ① 都 active
journalctl -u asrd -n 2 -o cat   # 看到 "load=11554ms" + "listening on /run/asrd.sock"
journalctl -u ttsd -n 2 -o cat   # 看到加载耗时 + socket 就绪
time python3 /root/helper/ttssrc/ttscli.py /run/ttsd.sock "你好" 1.0 /tmp/a.wav   # ② TTS ≈2s
printf '/tmp/t16.pcm\n' | python3 -c "import socket;s=socket.socket(socket.AF_UNIX);s.connect('/run/asrd.sock');s.sendall(b'/tmp/t16.pcm\n');print(s.makefile().readline())"  # ③ ASR ≈3.3s
```
端到端回环（放音 → 麦克风 → 出字）的目标值：**说完到出字 4.8 s**、起播到出字 9.3 s。
（用 `systemd-run --unit=vplay --collect /usr/bin/aplay -D plughw:2,0 /tmp/sv.wav` 放音，
`core.voice` 的 `start/poll/stop` 收字，`/proc/uptime` 打点。）

### 13.8 坑（两节合并 + 常驻专属）

1. **`-lm` 漏了**：`sqrt` 链接失败，cc 会先**删掉目标文件**再报错 → 守护起不来，且旧二进制已没了。先备份或用 `-o /tmp/asrd.new` 再 mv。
2. **垫片必须 `readlink -f`**：`voice.lua` 传的是相对文件名，垫片里 `cd` 之后 `read_wave_failed`，
   然后**静默回退**到 15 s 的老 whisper 二进制 —— 表现是"优化了但一点没快"。
3. **`pkill -f` 会杀掉自己的 shell** → 用 `pkill -x asrd` / `pkill -x ttsd`；
   清语音 loop 用带字符类的正则避免自匹配：`pkill -f 'lite-voice-[0-9]+/loop[.]sh'`。
4. **单连接串行**：`asrd` 一次只处理一个请求，所以"抢跑"必须用 `kill -0` 挡住第二个并发，
   否则两个请求在守护里排队，比不抢跑更慢。
5. **两个 onnxruntime 不能混**：sherpa 自带的那份（34 MB）放 `lib/sherpa/`，
   OCR 用的 1.29 放 `lib/`；混了就是 SIGILL 或段错误。
6. **int8 并不总是更快，但这里确实更快**：SenseVoice int8 RTF 0.78，fp32 RTF 1.09 且吐空串。
   （A53 无 i8mm，理论上 int8 吃亏，实测相反 —— 别凭理论选。）
7. **别用 `nohup`/`setsid` 起常驻**：本机这类进程会被回收，一律 `systemd-run` 或写 unit。
8. **改 `tts.lua` / `voice.lua` 要重启 lite**：进程内缓存了旧模块，改完不重启等于没改。

### 13.9 一条命令看全局

```bash
systemctl is-active asrd ttsd; amixer -c 2 sget PCM | grep 'Front Left:'
# 期望：active active / Playback 47 [75%] [-16.00dB] [on]
```
音量 47（75% / −16 dB）是**试听确认过的最终值**，`tts` 工具的 `volume` 参数只做临时改再恢复，
**绝不**写进 `alsactl` 状态。

---

## 十四、代码改动总账（每个 lua / c / sh / py 都在这）

> 这张表是**唯一权威清单**：本机所有被我改过或写过的源码文件，按类型分组，
> 标了**状态**（新建 / 改）与**改动要点**。新盒子照它摆位即可，不必翻散落的章节。
> 表格之外的 `.lua` 都是 lite 自带原文件（除注明"改"的两三个），不必管。

### 14.1 Lua（6 个 + 2 个测试脚本）

| 文件 | 大小 | 状态 | 作用 | 改动要点 |
|---|---|---|---|---|
| `/root/helper/tts.lua` | 21.2K<br>(21 744B) | **改** | 文本转语音（piper + sherpa 双引擎），`tts` 工具本体 | ①`run()` 加 `2>&1 < /dev/null`（原缺 stdin 重定向是**真死锁**隐患）；②`play_file()` 播放前存音量、播完恢复，`volume` 参数只在本次生效；③新增 `synth_daemon()` 走 `/run/ttsd.sock`（`LITE_TTSD_SOCK` / `LITE_TTSD=0`）；④`synth_sherpa()` 对 matcha 先试守护、失败回退静态二进制；⑤**`zh_digits()`（L320，调用点 L347）**：Matcha 的 lexicon 只认汉字数字，"下午3点"会念成"下午点"、纯数字直接 `generate failed` → 送出前把阿拉伯数字规整成汉字（含小数/百分号/负数分支），22 例单测全过，见 §16.3；⑥统一软件音量层 `LITE_TTS_GAIN`（`.env:25`，定值 **0.5**），在 `play_file()` 里做增益，硬件 PCM 仍 47/63 |
| `/root/helper/asr.lua` | 6.5K | **改** | 语音转文字（whisper.cpp 包装），`asr` 工具本体 | 加 `LITE_ASR_CTX`（覆盖 audio-ctx 帧数）、`LITE_WHISPER_QUANT`（量化后缀，默认 q5_1）、量化文件回退链。**现役语音模式不走它**，走 §13 的 asrd |
| `/root/helper/ocrfix.lua` | 729B | **新** | `ocrfix` 工具 | 进程内清 `package.loaded['ffi.ocr']` + Tools 实例上的 `ocr_module`，改 OCR 绑定**不用重启 lite**；配 `ocrfix.tool.json`（226B）做 schema |
| `/root/helper/voice/say.lua` | 654B | **新** | tts.lua 的 CLI 封装 | `lite-lua say.lua "字" [voice] [volume]`；也认 `VOICE_TTS_TEXT` / `VOICE_TTS_VOL`；给守护/脚本用，不起 lite |
| `/root/helper/voice/dvad.lua` | 5.4K | **新（已弃用）** | 常驻 VAD 录音机 | 自读 alsa 帧判静音、落 `log.jsonl`/`latest.txt`；**已被 `core.voice` 取代**，留着当"无 lite 时独立录音"的备胎 |
| `.local/share/lite/lua/core/voice.lua` | 18.7K<br>(19 152B) | **改** | lite 内置语音模式（`voice` 那套 start/poll） | ①`M.cfg` 加 SenseVoice 后端变量；②`M.backend` 按 `SENSEVOICE_BIN`/模型名**自动判** backend；③`asr_cmd` 加 sensevoice 分支（`-m -f -l -t -ng`）；④`script()` 生成的 `loop.sh`：RMS 门限改调 **`lite-rms`**（原 `od\|awk` 慢 5.5 倍）、加**静音首帧抢跑**（`kill -0` 挡并发）、`TAIL` 帧数可调；⑤`flush()` 去掉 pcm→wav 的 ffmpeg 转码，`.pcm` 直送 asrd；⑥**新增流式通道**（L108–L118 定义 `CTL`/`STREAM`/`onl()`，L179/226/237/251/254/260 使用）：说话中逐帧 `asrctl "SA frame.pcm"`，`SBEGIN` 开流、`SF` 立即出字、`SR` 复位；⑦**自听抑制 `TTBUSY`**（L131，`${TMPDIR}/lite-tts-busy`）：TTS 正在放音时 loop 不收音，避免把自己的播报当指令（误触发重入）；⑧块模式（`INCR`）保留但默认 **0**（实测打平/更慢，见 §17.4） |

| `/root/vt-driver.lua` | 1013B | **新（测试）** | 端到端计时驱动：跑一轮"喂 wav → 等出字"，打印 `asr_ms / total_ms / rtf` | `luajit vt-driver.lua <wav> [文本]`；用来量"说完到出字"，不是产品代码 |
| `/root/zh-cases.lua` | 1070B | **新（测试）** | `zh_digits()` 的 22 例单测（含小数、百分号、负数、量词、纯数字） | `luajit zh-cases.lua` → 期望 `22/22 通过` |

其余改过的核心文件：`.local/share/lite/lua/ffi/ocr.lua`（14.7K，加 `daemon_call()` 走 `ocrd` socket，掉线回退进程内）、
`.local/share/lite/lua/core/reload.lua`（1.7K，重扫 `helper/*.lua`，配 `ocrfix` 用）。

### 14.2 C（7 个源码 → 5 个二进制，另有 1 个只在 /tmp 的基测器）

| 源码 | 大小 | 产物 | 作用 | 改动/要点 |
|---|---|---|---|---|
| `/root/helper/asrsrc/asrd.c` | 12.0K<br>(12 266B) | `bin/asrd` **73 432B** | **ASR 常驻守护：离线 SenseVoice + 在线 zipformer 双通道** | unix socket `/run/asrd.sock`，一行路径进、一行 JSON 出；`.pcm` 按裸 s16le/16k/mono 读（免转码），`.wav` 用 `SherpaOnnxReadWave`；含 `trim_silence()` 掐首尾静音；失败回 `{"ok":0,"err":"read_wave_failed"}`；**新增在线通道**：`online_init()` 从 `ASR_ONLINE_ENC/DEC/JOIN/TOKENS/THREADS` 建 `SherpaOnnxOnlineRecognizer`（greedy，endpoint 关），`g_onl`/`g_ost`/`g_otext` + `online_reset()`；协议扩 `SBEGIN` / `SA <裸pcm>` / `SF` / `SR`，没配 `ASR_ONLINE_*` 时回 `{"ok":0,"err":"online_off"}` |
| `/root/helper/asrsrc/asrctl.c` | 1542B | `bin/asrctl` 70 984B | **asrd 的极薄客户端** | 只链 `libc`（不碰 sherpa）：`asrctl SBEGIN` / `SA /p.pcm` / `SF` / `SR` / `PING`，sock 取 `ASR_SOCK` 否则 `/run/asrd.sock`；每次约 **5ms**（python 垫片要 40ms），够每 0.5s 一帧地喂 |
| `/root/helper/asrsrc/onlinetest.c` | 2581B | `/tmp/onlinetest` | **流式 RTF 基测器**（不进 bin/） | 直接建 OnlineRecognizer 灌整段 pcm，打印 `rtf=`；用来选模型：14M → 0.268，multi-zh-hans-int8 → 0.604 |
| `/root/helper/asrsrc/rms.c` | 832B | `bin/lite-rms` 70 728B | 单帧 RMS 计算器 | 读一帧 s16le 打印整数 RMS；20 帧 0.105s vs `od+awk` 0.581s（**快 5.5 倍**），已接进 `voice.lua` 的 loop.sh |
| `/root/helper/ttssrc/ttsd.c` | 6.3K | `bin/ttsd` 72 304B | **matcha 常驻 TTS 守护** | 自己写的（官方 websocket server 只支持 ASR、0 个 matcha flag）；`main()` 从 `TTSD_ACOUSTIC/VOCODER/LEXICON/TOKENS/SOCK/THREADS` 取配置，`SherpaOnnxCreateOfflineTts` 一次，回 16-bit mono wav |
| `/root/helper/ocrsrc/ocr_simple.c` | 15K | `lib/libocr_simple.so` | PP-OCRv4 引擎主实现 | DB 检测 + CTC 识别，`segment.inc`/`rec.inc` 是后处理片段，`stb_image.h` 解码 |
| `/root/helper/ocrsrc/ocrd.c` | 4.0K | `bin/ocrd` 71 904B | 常驻 OCR 守护 | 同样避开每次加载 ORT；`ffi/ocr.lua` 的 `daemon_call()` 优先用它 |

`helper/ttssrc/c-api.h`（186K）是 sherpa-onnx **v2.0.3 官方头文件**，**不要改**，只为编译 ttsd/asrd 用。
`helper/ocrsrc/{d,d2,mini,mini2,tmain,inspect,newdb}.c` 是调试残留（dlopen 探针等），**不参与构建，可删**。

### 14.3 sh / py（5 个，另有 1 个运行时生成的 `loop.sh`）

| 文件 | 大小 | 状态 | 作用 | 要点 |
|---|---|---|---|---|
| `/root/helper/voice/sv-shim` | 2.7K | **新（v2）** | **冒充 whisper CLI 的垫片** | 收 `-m -f -l -t -ng`；**必须 `readlink -f`**（voice.lua 传相对名，不解析就 `read_wave_failed` 并静默回退 15s 老二进制）；优先 `<wav>.pcm` 直送 asrd，asrd 不在退化到一次性 sherpa；`SHIM_DEBUG=1` → `/tmp/shim.log` |
| `/root/helper/ttssrc/ttscli.py` | 1.4K | **新** | ttsd 的客户端 | `python3 ttscli.py <sock> <text> <speed> <out.wav>`；语速 ≠1.0 才带 `SPD=` 前缀；回 JSON，失败返回非 0 让 `tts.lua` 回退 |
| `/root/melo_get.sh` | — | 新 | 拉 melo 模型（hf-mirror） | 见 §4.1 |
| `/root/matcha_get.sh` | — | 新 | 拉 matcha 模型 | 见 §4.1 |
| `/root/usbwatch.sh` | — | 新 | USB 插拔监视 | 见 §4.1 |
| `<work>/loop.sh` | 3.6K | **运行时生成** | `voice.lua:script()` 用 `string.format` 渲染出来的**收音主循环** | **不要手改**（下次 start 就被覆盖）；改模板去 `voice.lua`。头部变量全是模板占位符，顺序见 §17.5 |
| `<work>/merge.py` | 1.1K | **运行时生成** | 块模式交界去重（按字符比对，忽略标点/空白，UTF-8 安全） | 同样内嵌在 `voice.lua` 的 heredoc 里；`INCR=0` 时生成但不用 |

### 14.4 systemd unit（4 个，前三个有仓库副本）

| unit | 作用 | 关键字段 | 仓库副本 |
|---|---|---|---|
| `asrd.service` | SenseVoice 守护 | `LD_LIBRARY_PATH=…/lib/sherpa`、`ASR_MODEL`、`ASR_TOKENS`、threads **2**、lang auto、itn 1、`Restart=always`、`Nice=-5`；新增 6 个 `ASR_ONLINE_{ENC,DEC,JOIN,TOKENS,THREADS}`（不配则在线通道 `online_off`，只跑离线）；冷启到可连 ≈**19 s**（离线 11.5 s + 在线 6.8 s） | `helper/units/asrd.service` |
| `ttsd.service` | matcha 守护 | 5 个 `TTSD_*` 路径变量、threads 4、同样自愈 | `helper/units/ttsd.service` |
| `ocrd.service` | OCR 守护 | **只有 `ExecStart` 一条路**（`ocrd.c` 只读 argv，不认 `Environment=`） | `helper/units/ocrd.service` |
| `zram-swap.service` | zram swap | 手写，不用 generator（见 §6） | 无（本机专属，配置见 §6.4） |

仓库副本**全部改成 `%h` 说明符**（`%h/.local/share/lite/bin/…`、`%h/models/…`），
不再写死 `/root`，所以 root / 普通用户、121 / 123 都是同一份。
装法与 scp 流程见 §18（`helper/units/README.md` 是同文的简短版）。

### 14.5 改动落地的代价（一定要记住）

- **改 `.lua` → 重启 lite 才生效**（进程缓存旧模块）；只有 `ocr.lua` 能靠 `ocrfix` 热加载。
- **改 `.c` → 重编 + `systemctl restart <daemon>`**；注意 `cc` 编译失败会**先删旧二进制**（漏 `-lm` 那次就是这么挂的），建议 `-o /tmp/x.new` 再 `mv`。
- **改 shim / 守护配置 → 不用重启 lite**，下一次调用即生效。
- 验证一句话：`systemctl is-active asrd ttsd ocrd` + `amixer -c 2 sget PCM | grep 'Front Left:'`（期望 47）。

---

---

## 十五、常驻进程怎么启动（TTS / ASR 日常操作手册）

> §11、§12 讲的是"为什么要常驻、怎么编出来的"，**本节只讲每天要用的那几个动作**。
> 两个守护都用 systemd unit 常驻，进程自己 `bind()` unix socket（**没有 `.socket` 单元**）。

### 15.1 一句话版

```bash
systemctl start asrd ttsd          # 起（已 enable，正常开机自动起，一般不用手动）
systemctl status asrd ttsd         # 看
systemctl restart asrd             # 改完模型/二进制就重启单个
journalctl -u asrd -n 30 -o cat    # 看日志（模型加载耗时就在这儿）
```

| | `asrd` = 语音转文本 | `ttsd` = 文本转语音 |
|---|---|---|
| unit | `/etc/systemd/system/asrd.service` | `/etc/systemd/system/ttsd.service` |
| 仓库内副本 | `/root/helper/units/asrd.service`（与 /etc 逐字节一致） | `/root/helper/units/ttsd.service` |
| 二进制 | `/root/.local/share/lite/bin/asrd` | `/root/.local/share/lite/bin/ttsd` |
| socket | `/run/asrd.sock`（0666） | `/run/ttsd.sock`（0666） |
| 协议 | 一行 **pcm/wav 文件路径**进 → 一行 JSON 出 | 一行 `[SPD=x.xxx<TAB>]文本`进 → 客户端收 wav 落盘 |
| 线程 | `ASR_THREADS=2` | `TTSD_THREADS=4` |
| 冷启到"真能连" | **12.8 s**（实测） | **18.5 s**（实测） |
| RSS | ≈350 MB | ≈210 MB |
| 自启 | `enabled`、`Restart=always`、`Nice=-5` | 同左 |

两个 unit 的 `Restart=always RestartSec=2~3` 意味着**崩溃会自己回来**；
模型参数全在 unit 的 `Environment=` 里（`*_MODEL / *_TOKENS / *_SOCK / *_THREADS`），改参数不动代码。

### 15.2 ⚠️ 就绪判定：socket 文件存在 ≠ 服务可用（本节最重要的一条）

**`systemctl stop` 不会删 socket 文件。** 残留的 `/run/ttsd.sock`、`/run/asrd.sock`
让 `[ -S ]` 判断永远为真，刚 `start` 完立刻去连就是：

```
ttscli: [Errno 111] Connection refused
```

实测：`start` 后 **0.15 s** socket 文件就在了，但真正能连上要 **18.5 s（ttsd）/ 12.8 s（asrd）**——
因为 `bind()` 发生在**模型加载之后**（`ttsd.c:156` 建 TTS → `:160 unlink` → `:166 bind`）。
启动脚本必须用 connect 探针，不能看文件：

```bash
# 等 asrd 真正可用（换 ttsd 就改路径）
until python3 -c '
import socket,sys
s=socket.socket(socket.AF_UNIX); s.settimeout(1)
try: s.connect("/run/asrd.sock")
except OSError: sys.exit(1)
'; do sleep 0.3; done; echo asrd ready
```

等价做法是等日志那一行：`journalctl -u asrd -f -o cat | grep -m1 'listening on'`。

两个守护都在 `bind` 前 `unlink()` 旧路径（`asrd.c:182`、`ttsd.c:160`），所以**残留文件无害**，
不用手动 `rm`。反过来也别乱删：`rm /run/*.sock` 不会打断运行中的服务（inode 还在），
但新客户端会找不到入口，只能等重启。

### 15.3 手动验证（不经过 lite，绕过所有缓存直接打 socket）

```bash
# TTS：合成一句（成功返回 0 且 wav 落地；失败非 0，tts.lua 据此回退到原二进制）
python3 /root/helper/ttssrc/ttscli.py /run/ttsd.sock "你好，这是常驻进程" 1.0 /tmp/t.wav
/usr/bin/ffprobe -v error -show_entries format=duration -of csv=p=0 /tmp/t.wav

# ASR：送一个 16k 单声道 s16le 的 .pcm（也认 wav），拿一行 JSON
printf '/tmp/probe.pcm\n' | python3 -c '
import socket,sys
s=socket.socket(socket.AF_UNIX); s.connect("/run/asrd.sock")
s.sendall(sys.stdin.buffer.readline()); print(s.makefile().readline())'
# → {"ok":1,"text":"…","ms":3307}
```

`.pcm` 后缀 = 裸 s16le / 16 kHz / 单声道，**不用先转 wav**（`sv-shim` 已优先送 pcm，省掉一次 ffmpeg）；
`.wav` 走 `SherpaOnnxReadWave`，采样率由头决定，22.05 kHz 会内部重采样（日志里能看到 resampler）。

### 15.4 停止后的表现（回退链：常驻是加速层，不是单点故障）

```bash
systemctl stop ttsd     # → tts.lua 回退到静态二进制，18 s 级；英文 piper 不受影响
systemctl stop asrd     # → sv-shim 连不上 socket → 旧 whisper 二进制，15 s 级
```

功能仍可用，只是慢回 15–18 s。也可以用环境变量压住（给 lite 用）：

| 变量 | 作用 |
|---|---|
| `LITE_TTSD=0` | 完全不用 ttsd，直接走静态二进制 |
| `LITE_TTSD_SOCK` | 覆盖 ttsd socket 路径（默认 `/run/ttsd.sock`） |
| `ASR_SOCK` | `sv-shim` 用的 socket 路径（默认 `/run/asrd.sock`） |

### 15.5 新盒子首次部署（顺序别反）

**二进制不要手工拷**——`tools/package.sh` 会调 `helper/build.sh` 交叉编出来再进包，`install.sh` 铺到
`<app>/bin`；手工 cp 的那份会被下次安装 `rm -rf` 清掉（§13.6 的编译命令只用于排错）。

```bash
# ① 开发机打包（语音守护 + sherpa 运行库 + 可选 ORT）
LITE_SYSROOT=~/arm64-sysroot ./build_arm64.sh --package --deploy root@<盒子>
#   要装完即自足（连 34MB libonnxruntime 一起）：前面加 LITE_DIST_WITH_ORT=1

# ② 确认二进制与运行时在位（rpath 是 $ORIGIN 相对的，摆对目录就能跑）
ls ~/.local/share/lite/bin/{asrd,ttsd,ocrd} ~/.local/share/lite/lib/sherpa/

# ③ unit 落位（仓库里就有，别现场手打，也别从旧盒子复制）
cp /root/.local/share/lite/helper/units/{asrd,ttsd,ocrd}.service /etc/systemd/system/

# ④ 重载 + 开机自启 + 立即起
systemctl daemon-reload && systemctl enable --now asrd ttsd ocrd

# ⑤ 等"真就绪"（connect 探针，见 15.2），别用 sleep 5 糊弄
# ⑥ 各打一发验证（见 15.3）
```

先起 `asrd` 再起 `ttsd` 不是硬依赖，但两者都卡在开机 CPU 峰值上，
同时起会让各自加载慢 2–4 s（`Nice=-5` 只缓解，4×A53 上两个 ONNX 初始化互抢）。

### 15.6 排错对照表

| 现象 | 原因 | 处理 |
|---|---|---|
| `Connection refused` | 没起 / 还在加载（12.8–18.5 s）/ socket 是残留文件 | `systemctl status` + `journalctl -n 30`，用 connect 探针等 |
| `active` 但一直连不上 | 模型路径写错，`CreateXxx` 后退出并被 `Restart=always` 反复重启 | 日志找 `failed`，核对 `Environment=` |
| 连上了但 `read_wave_failed` | 传了相对路径，垫片 `cd` 后找不到 | 垫片必须 `readlink -f`（§13.8 第 2 条） |
| SIGILL / 段错误 | 混进了两版 onnxruntime（apt 的 1.21 vs 1.29） | 只留 `<app>/lib/sherpa/libonnxruntime.so` 一份；`ldd` 看谁先被解到，`/usr/lib` 那份要么升级要么 rpath 压住 |
| `cannot open shared object file: libonnxruntime.so` | 打包没带 ORT 且目标机也没装 | `LITE_DIST_WITH_ORT=1` 重打，或目标机装 ORT 1.29 |
| 改了 `tts.lua`/`voice.lua` 没反应 | lite 进程缓存旧模块 | 重启 lite（守护不用动） |
| C 源码改完没变化 | `cc -o` 先删旧二进制再链接失败 | 编到 `/tmp/x.new` 再 `mv`（§13.8 第 1 条） |
| 语音只能一个人用 | 只有单麦克风 | 第二个 loop 会 `Device or resource busy` |

### 15.7 改守护代码后的完整重启流程

```bash
cd /root/helper/asrsrc && cc -O2 -o /tmp/asrd.new asrd.c -I/root/helper/ttssrc \
  -L/root/.local/share/lite/lib/sherpa -lsherpa-onnx-c-api -lonnxruntime -lm \
  -Wl,-rpath,/root/.local/share/lite/lib/sherpa && mv /tmp/asrd.new /root/.local/share/lite/bin/asrd
systemctl restart asrd
# 等 connect 探针通过（≈12.8 s），再按 15.3 打一发
```

`systemctl restart` 之后 **lite 不用重启**（每次调用重新连 socket）；只有改 `lua/` 才需要重启 lite。

---

## 十六、tts.lua 两个隐蔽 bug（2026-11-29 修复）

### 16.1 `< /dev/null` 顶掉了自己的 stdin 重定向 → 英文 TTS 全废

`run()` 为了消灭「tts 工具卡死」，在所有命令尾部追加 `2>&1 < /dev/null`：

```lua
local p = io.popen(cmd .. " 2>&1 < /dev/null", "r")
```

这个保护本身是对的（io.popen 的子进程继承终端 stdin，piper/sherpa 一读就永久阻塞），
但它跟 piper 那条命令打起来了。原 piper 命令把文本用管道喂进去：

```sh
cd <root> && printf '%s' 'hello' | LD_LIBRARY_PATH=<root> ./piper -m ... -f out.wav ... -q
```

追加后变成 `... ./piper ... -q 2>&1 < /dev/null`。重定向**从左到右解析、最后一个生效**，
于是 `< /dev/null` 覆盖了管道的输入，piper 读到 EOF 立刻退出、不写 wav：

```
printf … | piper … -q            → /tmp/p1.wav 51360 bytes   OK
printf … | piper … -q </dev/null → 无输出、无 wav            FAIL
```

对外表现：`tts 失败: 合成失败 exit nil`。中文走 ttsd socket（不碰 stdin）所以没受影响，
只有英文/piper 路径（`en_US-lessac-medium`、`zh_CN-huayan-medium`）坏。

**修法**（两点都要）：

1. `run(cmd, own_stdin)`：命令自己已经把 stdin 重定向到普通文件时，不再追加 `< /dev/null`
   （`own_stdin=true` 时只加 `2>&1`）。此时 stdin 是普通文件，不会去读终端，死锁风险不存在。
2. `synth_piper()` 不再用 `printf | piper`：把文本写进 `os.tmpname()` 临时文件，
   命令改成 `… ./piper … -q < <tmpfile>`，调用 `run(cmd, true)`，结束后 `os.remove(tmpfile)`。

验证：英文 `hello world` 3.75 s 出 1.198 s wav；`sleep 60 |` 挂着不结束的 stdin 也 4 s 内返回
（防卡死没退化）；临时文件 `os.remove` 生效（探测串残留 0 个）。

### 16.2 `wav_seconds()` 按固定偏移读 → seconds=0.00、rtf 四位数

原实现假定 44 字节标准头：`byteRate = u32(29)`、`dataSize = u32(41)`。
piper/ffmpeg 产出的 wav 会在 `fmt ` 之后插一个 `LIST`/`INFO`（`ISFT Lavf61.7…`），
于是偏移 41 读到的是 `LIST` 块长度（26 字节），不是 `data` 长度：

```
seconds = 26 / 40260 = 0.0006 → 报成 0.00，rtf = elapsed/0.00 → 6784.62
```

**修法**：正经走一遍 chunk 链。读 4096 B 头，从偏移 12 起逐个块：
`fmt ` 取 byteRate（`pos+16`，每帧字节 × 采样率），`data` 取块长
（为 0 或 0xFFFFFFFF 表示流式写头，退回 `文件大小 - (pos+8)`），块按偶数字节对齐。

验证（工具自报 vs `ffprobe`）：英文 2.38 vs 2.3827 s；中文 4.03 vs 4.0346 s。

### 16.3 注意

- 改的是 `/root/helper/tts.lua`，**lite 主进程要重启才生效**（模块已缓存）。
- 播放不动音量：播前播后 `amixer -c 2 sget PCM` 都是 `47 [75%] [-16.00dB]`
  （`volume` 参数仍是 save→set→play→restore 的瞬态语义）。
- 顺手确认：`/tmp/lua_XXXXXX` 不是 tts 的泄漏，那是 lite 自己的 bash 工具临时文件
  （内容就是 shell 命令文本）；tts 的临时文件跑完即删。

---

## 十七、下载 / 编译 / 模型 总账（照这份能从零复现）

> 本章回答三个"东西从哪来"：**运行时库**从哪下载、**源码**怎么编、**模型**是哪几个文件。
> 所有大小都是本机 `stat` 实测，路径都是绝对路径，可直接 `ls` 核对。核对办法在 §17.6。

### 17.1 运行时库：sherpa-onnx 2.0.3（预编译，不自己编）

`/root/.local/share/lite/lib/sherpa/` —— **本机唯一一份 sherpa 运行时**，`asrd`/`ttsd` 都靠它：

| 文件 | 大小 | 作用 |
|---|---|---|
| `libsherpa-onnx-c-api.so` | 5 236 496 B | 我们调的 C ABI（`SherpaOnnxCreateOfflineTts` / `CreateOnlineRecognizer` …） |
| `libsherpa-onnx-cxx-api.so` | 283 488 B | c-api 的依赖层（C++ 实现），**必须一起放**，否则 `ldd` 挂 |
| `libonnxruntime.so` | 34 606 912 B | ONNX Runtime **1.28.2**（随包带的，别换成系统那个） |

- **来源（已实测核对，不是猜的）**：`k2-fsa/sherpa-onnx` release **v2.0.3**（2026-11-22 发）里的
  **`sherpa-onnx-v2.0.3-linux-aarch64-shared-cpu-lib.tar.bz2`**（12 796 603 B）。
  注意选 **`-cpu-lib`** 那个：同 tag 下 `-gpu-onnxruntime-*`、`-axcl-`、`-rknn-`、`-static-` 全是别的硬件/静态版，
  下错了要么体积翻倍要么 `dlopen` 失败。包里就三个文件，路径是 `lib/`：

  ```bash
  export https_proxy=http://127.0.0.1:7890 http_proxy=http://127.0.0.1:7890
  U=https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3
  F=sherpa-onnx-v2.0.3-linux-aarch64-shared-cpu-lib.tar.bz2
  curl -sL -C - -o /tmp/$F $U/$F
  sha256sum /tmp/$F     # 期望 e67c22b1d06a20cd5e1577d14be2d80d9be7cf555dc0732b9af3dbc37843a5dc
  tar -xjf /tmp/$F -C /tmp
  D=/root/.local/share/lite/lib/sherpa; mkdir -p $D
  cp /tmp/sherpa-onnx-v2.0.3-linux-aarch64-shared-cpu-lib/lib/*.so $D/
  md5sum $D/*.so
  # 期望 fdddf56956926289c2210aab32655e69  libonnxruntime.so
  #      4a97239c36ecdd66831928b59bc238e4  libsherpa-onnx-c-api.so
  #      20c20a1923d0bd71cc38a9691c605e53  libsherpa-onnx-cxx-api.so
  ```

  **核对结论**：本机这 3 个 `.so` 与 2026-11-29 重新下载的官方包 **逐字节相同**（`cmp` 全 IDENTICAL，md5 三个全一致）。
  国内直连慢时可加 `https://ghfast.top/` 前缀；有代理就直连，本机走的就是代理。
- **版本验证**（别只看文件名）：
  ```bash
  strings /root/.local/share/lite/lib/sherpa/libsherpa-onnx-c-api.so | grep -x '2\.0\.3'   # 2.0.3
  strings /root/.local/share/lite/lib/sherpa/libonnxruntime.so | grep -m1 -xE '1\.[0-9]+\.[0-9]+'  # 1.28.2
  ```
- **链接方式**：编译时 `-L…/lib/sherpa -lsherpa-onnx-c-api -lonnxruntime -lm`，
  并给二进制打 `-Wl,-rpath,/root/.local/share/lite/lib/sherpa`（`readelf -d bin/asrd | grep RUNPATH` 可验），
  unit 里**另有** `LD_LIBRARY_PATH` 兜底——两条都留着，换机器漏一条还有一条。
- **绝不能和 OCR 的 onnxruntime 混**：OCR 走 `/root/.local/share/lite/lib/libonnxruntime.so`（pip wheel 1.29，§8），
  sherpa 走 `lib/sherpa/`。混了就是 SIGILL / 段错误，两套互不 `dlopen`。

### 17.2 头文件：`c-api.h` 必须与库同版本（这条踩过，会段错误）

| 副本 | 大小 | 用途 |
|---|---|---|
| `/root/helper/asrsrc/c-api.h` | 186 217 B | 编 `asrd` / `asrctl` / `onlinetest` |
| `/root/helper/ttssrc/c-api.h` | 186 217 B | 编 `ttsd`（结构体定义要与 asrd 一致） |

- 两份都是 sherpa-onnx **v2.0.3** 的官方 `c-api.h`（上游 `sherpa-onnx/c-api/c-api.h` **raw 下载**，不是源码包）。
- **血案**：用 v1.12.x 的头 + 2.0.3 的库 → `OfflineRecognizerConfig` 结构体尺寸对不上
  （错的头算出 4xx B，真库要 **624 B**），`SherpaOnnxCreateOfflineRecognizer` 直接段错误，
  `journalctl` 里只有 `signal=11`。判据：`sizeof(OfflineRecognizerConfig)` 应为 **624**。
- 换库必换头，**头跟库成对出现**；头文件不要手改（里面有 `SherpaOnnxOnline*` 全套声明，§17.3 的在线通道全靠它）。

### 17.3 编译命令总账（6 个产物，全部本机 `cc` 现编）

**不要 `-o` 直接覆盖正在跑的二进制**：链接失败时 `cc` 会先把旧文件截断成 0 字节，
守护就起不来了（§14.5 那条教训）。一律先编到 `/tmp` 再 `mv`。

```bash
SH=/root/.local/share/lite/lib/sherpa
CB="-I/root/helper/ttssrc -L$SH -lsherpa-onnx-c-api -lonnxruntime -lm -Wl,-rpath,$SH"
cd /root/helper/asrsrc

# ① asrd（离线 SenseVoice + 在线 zipformer，两个通道同一个二进制）
cc -O2 -o /tmp/asrd.new asrd.c $CB && mv /tmp/asrd.new /root/.local/share/lite/bin/asrd

# ② asrctl（socket 客户端，只链 libc，不碰 sherpa）
cc -O2 -o /tmp/asrctl.new asrctl.c && mv /tmp/asrctl.new /root/.local/share/lite/bin/asrctl

# ③ onlinetest（RTF 基测器，只留在 /tmp，不进 bin/）
cc -O2 -o /tmp/onlinetest onlinetest.c $CB

# ④ lite-rms（单帧 RMS，只链 libc；voice.lua 的 loop.sh 每 0.5s 调一次）
cc -O2 -o /tmp/lite-rms.new rms.c -lm && mv /tmp/lite-rms.new /root/.local/share/lite/bin/lite-rms

# ⑤ ttsd（matcha 常驻 TTS）
cc -O2 -o /tmp/ttsd.new /root/helper/ttssrc/ttsd.c $CB && mv /tmp/ttsd.new /root/.local/share/lite/bin/ttsd

# ⑥ ocrd / libocr_simple.so（OCR，走另一套 ORT，别混 §17.1）
gcc -O2 -fPIC -shared -I/usr/include/onnxruntime /root/helper/ocrsrc/ocr_simple.c \
    -o /root/.local/share/lite/lib/libocr_simple.so -L/root/lib/ort -lonnxruntime -lm
gcc -O2 -I/usr/include/onnxruntime /root/helper/ocrsrc/ocrd.c \
    -o /tmp/ocrd.new -L/root/lib/ort -lonnxruntime -lm && mv /tmp/ocrd.new /root/.local/share/lite/bin/ocrd
```

产物与大小（`ls -l` 可核）：

| 产物 | 大小 | 源码 | 备注 |
|---|---|---|---|
| `bin/asrd` | 73 432 B | `asrsrc/asrd.c` (12 266 B) | `NEEDED: libsherpa-onnx-c-api.so + libm + libc`，带 RUNPATH |
| `bin/asrctl` | 70 984 B | `asrsrc/asrctl.c` (1 542 B) | `NEEDED: libc` 仅此一个 |
| `bin/lite-rms` | 70 728 B | `asrsrc/rms.c` (832 B) | `NEEDED: libc + libm` |
| `bin/ttsd` | 72 304 B | `ttssrc/ttsd.c` (6.3K) | 同 asrd 的依赖 |
| `bin/ocrd` | 71 904 B | `ocrsrc/ocrd.c` (4.0K) | 链 `lib/` 下那份 ORT 1.29 |
| `lib/libocr_simple.so` | 144 816 B | `ocrsrc/ocr_simple.c` (15K) | 还有 `segment.inc`/`rec.inc` 后处理片段 |

改完 C 的完整落地顺序：**编 → `systemctl daemon-reload`（改了 unit 才需要）→ `systemctl restart asrd` → 等 connect 探针（≈19 s）→ 打一发验证**（§15.2 / §15.7）。

### 17.4 模型总账（每个我都标了用途和"能不能删"）

| 路径 | 大小 | 谁在用 | 能不能删 |
|---|---|---|---|
| `/root/models/sensevoice/model.int8.onnx` + `tokens.txt` | 239 MB + 316 KB | `asrd` **离线**通道（`ASR_MODEL`/`ASR_TOKENS`） | 不能，主力 ASR |
| `/root/models/stream/sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23/`<br>`encoder…int8.onnx` 21 621 684 B<br>`decoder…int8.onnx` 1 888 682 B<br>`joiner…int8.onnx` 1 795 562 B<br>`tokens.txt` 48 697 B | 25 MB | `asrd` **在线**通道（`ASR_ONLINE_ENC/DEC/JOIN/TOKENS`） | 不能，流式主力 |
| `/root/models/stream/sherpa-onnx-streaming-zipformer-multi-zh-hans-int8-2023-12-13/`<br>`encoder…int8.onnx` 70 104 213 B<br>`decoder…onnx` 5 165 084 B<br>`joiner…int8.onnx` 1 033 417 B<br>`tokens.txt` 18 626 B | 73 MB | **没在用**（对比测试：RTF 0.60 且掉尾字） | 可删，留着备查 |
| `/root/models/sherpa/matcha-icefall-zh-baker/`<br>`model-steps-3.onnx` 75 624 188 B + `lexicon.txt` 1 363 705 B + `tokens.txt` 19 591 B + `date/number/phone.fst` + `dict/` | 87 MB | `ttsd` 中文 TTS（**默认声音 zh-baker**） | 不能 |
| `/root/models/sherpa/vocos-22khz-univ.onnx` | 53 884 024 B | matcha 的声码器（`TTSD_VOCODER`） | 不能 |
| `/root/models/piper/{zh_CN-huayan-medium,en_US-lessac-medium}.onnx` | 各 63 204 294 B | piper 老通路（`voice=zh_CN-huayan-medium` / 英文默认）；`ttsd` 不在时是唯一出路 | 不能 |
| `/root/models/whisper/ggml-{tiny,base}-q5_1.bin` | 32 MB / 60 MB | 旧 whisper 后端（`helper/asr.lua`），**语音模式已不走它** | 可删（留着当兜底也行） |
| `/root/models/ocr/ch_PP-OCRv4_{det,rec}_infer.onnx` + `ppocr_keys_v1.txt` | 4.7 MB + 10.9 MB | `ocrd` | 不能 |

**下载地址（2026-11-29 逐个 `curl -I` 实测 200，体积是服务器 `Content-Length`）**：

```bash
export https_proxy=http://127.0.0.1:7890 http_proxy=http://127.0.0.1:7890
B=https://github.com/k2-fsa/sherpa-onnx/releases/download
# 离线 ASR（1.05 GB 包，只用其中 model.int8.onnx + tokens.txt，其余可删）
curl -sL -C - -O $B/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17.tar.bz2
# 在线流式 ASR - 14M（25 MB，本机主力）
curl -sL -C - -O $B/asr-models/sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23.tar.bz2
# 在线流式 ASR - multi-zh-hans（73 MB，没用，备查）
curl -sL -C - -O $B/asr-models/sherpa-onnx-streaming-zipformer-multi-zh-hans-int8-2023-12-13.tar.bz2
# 中文 TTS（matcha zh-baker）
curl -sL -C - -O $B/tts-models/matcha-icefall-zh-baker.tar.bz2
# matcha 的声码器（单文件，53 884 024 B，与本机体积一致）
curl -sL -C - -O $B/vocoder-models/vocos-22khz-univ.onnx
```

| 包 | 服务器体积 | 解压根 |
|---|---|---|
| `asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17.tar.bz2` | 1 047 870 769 B | `sherpa-onnx-sense-voice-…/`（**只要 int8 + tokens**） |
| `asr-models/sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23.tar.bz2` | 74 004 050 B | 同名目录 |
| `asr-models/sherpa-onnx-streaming-zipformer-multi-zh-hans-int8-2023-12-13.tar.bz2` | 62 041 550 B | 同名目录 |
| `tts-models/matcha-icefall-zh-baker.tar.bz2` | 75 455 267 B | `matcha-icefall-zh-baker/` |
| `vocoder-models/vocos-22khz-univ.onnx` | 53 884 024 B | 单文件，直接落到 `models/sherpa/` |

解包后按 §17.4 第一张表的路径摆好，再 `systemctl restart asrd ttsd`。
`asrd` 起不来看 `journalctl -u asrd -n 30 -o cat`：报 `load model failed` 九成是路径写错或少了 `tokens.txt`。

模型来源记法：matcha / melo 走 `/root/matcha_get.sh`、`/root/melo_get.sh`（`hf-mirror.com`，见 §4.1）；
sensevoice 与两个 zipformer 是 sherpa-onnx 官方 HF 仓库同名 release（`csukuangfj/…-2024-07-17`、`…-2023-02-23`、`…-2023-12-13`）。

### 17.5 流式实测数据（选模型 / 定参数的依据，别再重复试）

测法：`asrd` 常驻（加载不重复付费），同一段 pcm 灌给在线/离线两条路，`onlinetest` 报 `rtf=`。

| 素材 | 长度 | 离线 SenseVoice（现状） | 在线 14M zipformer | 在线 multi-zh-hans-int8 |
|---|---|---|---|---|
| `vt-in.wav` | 6.99 s（说话 0.6–4.5 s） | 端到端 +9.48 s | **RTF 0.268** | RTF 0.604（掉尾字） |
| `vt-in2.wav` | 4.96 s | 端到端 +11.83 s | **RTF 0.293** | RTF 0.663（掉尾字） |
| 单帧（0.5 s） | — | — | **0.08–0.17 s/帧** | 0.3 s+/帧 |

读法：14M 在线每 0.5 s 帧只花 0.08–0.17 s，**说话时就把活干完了**，`SF` 返回 `ms=0`
（文字已经在那儿了）→ 说完只剩"等尾静音（`TAIL=1.5`）"，这才是 1.5–2 s 的来源。
离线通道 RTF≈0.95，延迟 ≈ 语句长度，长句必超 2 s。

**块模式（`INCR`）为什么默认关**：实测 8.54 s / 12.11 s（4 s / 5 s 素材），
比纯离线（9.48 / 11.83）**打平甚至更慢**——2.0 s 块 + 0.5 s 重叠的额外算力，正好抵掉"提前起跑"省下的。
块长红线：**<1.5 s 的块会瞎猜**（hallucinate），2.0 s + 0.5 s 重叠才和整段解码对齐。
准确度代价：14M 在线比 SenseVoice 略弱（`把客厅的灯关掉` → `大客厅的灯关掉`，1.0 s 短句 → `大客厅`），
**所以在线通道是"抢延迟"，离线通道留着当"要准"的备选**，`LITE_VOICE_STREAM=0` 即退回纯离线。

### 17.6 `loop.sh` 模板占位符顺序（改模板必看，错了值会串位）

`voice.lua:script()` 用一次 `string.format(模板, …)` 渲染 `loop.sh`，**13 个占位符按出现顺序**取值：

| # | 占位符所在变量 | 取值 | 串位的后果 |
|---|---|---|---|
| 1 | `cd "%s"` | 工作目录 `dir` | 日志/中间文件落错地方 |
| 2 | `FF="%s"` | `c.ff`（`/usr/bin/ffmpeg`） | 用 PATH 里静态版 → 没有 alsa，一个字节都收不到 |
| 3 | `BI="%s"` | `M.backend(c)`（`sv-shim`） | 后端判错，走 whisper 老路 15 s |
| 4 | `%s` (ASR 命令) | `asr` 函数串 | 每段识别命令坏 → 全空 |
| 5–8 | `TAIL/MINF/MAXF/THR` | `tailf/minf/maxf/thr`（秒数×2、dB→RMS） | 切段/门限全乱 |
| 9 | `INCR=%d` | `c.incr`（默认 **0**） | 误开块模式，白烧 CPU |
| 10 | `STREAM=%d` | `c.stream`（默认 **1**） | 0 → 退回整段离线，延迟回到句长 |
| 11 | `CB=%d` | `c.blkf`（块帧数，默认 4） | 块长错 → 瞎猜/丢字 |
| 12 | `-f %s` | `c.fmt`（`alsa`） | 格式错，ffmpeg 立刻退出 |
| 13 | `-i "%s"` | `c.mic`（`plughw:4,0`） | 打错设备号 → `Device or resource busy` |

核对办法（**改完模板先跑这一步，别等听不出来才查**）：

```bash
luajit -e 'local f=dofile("/tmp/render.lua")'   # 或直接 voice start 后看生成文件
grep -nE '^(FF|BI|TAIL|MINF|MAXF|THR|INCR|STREAM|CB)|-f alsa -i' <work>/loop.sh
# 期望：FF=/usr/bin/ffmpeg、BI=/root/helper/voice/sv-shim、TAIL=3、INCR=0、STREAM=1、CB=4、
#      最后一行 "$FF" … -f alsa -i "plughw:4,0" …
bash -n <work>/loop.sh && echo BASH_SYNTAX_OK
```

`STREAM` 还有一道自保：`[ -n "$CTL" ] || STREAM=0`——`asrctl` 不在就直接退化，不会因为缺客户端把整条链路弄死。

### 17.7 现状与待办（截至 2026-11-29 20:10）

已落地：`asrd` 双通道（离线 + 在线，`online=on load=6836ms`，冷启到可连 ≈19 s）；
`asrctl` / `onlinetest` / 两个 zipformer 模型 / v2.0.3 库与头文件全部就位；
`voice.lua` 的流式接线（`SBEGIN`/`SA`/`SF`/`SR`）与 `TTBUSY` 自听抑制已写进模板；
`asrd.service` 已含 6 个 `ASR_ONLINE_*`；asrd/ttsd/ocrd 三守护 `active`。

还没做完（**别当成已完成**）：流式路径的**端到端 FIFO 计时验收**未跑完——
即"真人对着麦说一句长句，测说完到 `PUBLISH` 的毫秒数"尚未有定论数据；
已有的是分段实测（帧级 0.08–0.17 s、`SF` 即返）和短句端到端 1.38–1.55 s。
验收脚本：`/root/vt-driver.lua` + `/tmp/vt-in{,2,3p}.wav`，目标 ≤2 s，
对照文本 `明天下午3点开项目评审会，请提前把材料发给我。`。

### 17.8 一条命令自查（文档与磁盘是否还对得上）

```bash
stat -c '%s %n' /root/helper/asrsrc/{asrd.c,asrctl.c,onlinetest.c,rms.c,c-api.h} \
  /root/helper/tts.lua /root/.local/share/lite/lua/core/voice.lua \
  /root/.local/share/lite/bin/{asrd,asrctl,lite-rms,ttsd,ocrd} \
  /root/.local/share/lite/lib/sherpa/*.so | sort -k2
systemctl is-active asrd ttsd ocrd
journalctl -u asrd -n 5 -o cat | grep -E 'online=|listening'
md5sum /root/helper/asrsrc/c-api.h /root/helper/ttssrc/c-api.h   # 两个哈希必须一致
```


## 十八、开机自启：unit 必须 scp 到发布机器（2026-11-29 补）

**症状**：盒子装好 lite、`bin/` 里三个 daemon 都在，但断电重启后 `#语音模式` 卡 25 s、
OCR 报连不上 socket。原因不是代码——是 `/etc/systemd/system/` 里没有 unit，
守护从来没被拉起过（当时 `systemctl is-active` 是 active，因为那是手工 start 的）。

**关键事实**：`tools/release.sh` / `install.sh` **只写 `$LITE_HOME`，不碰 `/etc/systemd/system`**。
unit 属于系统层，必须单独一步，且这一步不可省。

### 18.1 五个 unit 分两类，装法不一样

| unit | 谁生成 | 装法 |
|---|---|---|
| `asrd.service` | 仓库文件 | `scp helper/units/asrd.service` |
| `ttsd.service` | 仓库文件 | `scp helper/units/ttsd.service` |
| `ocrd.service` | 仓库文件 | `scp helper/units/ocrd.service` |
| `lite-serve.service` | 脚本生成（参数化 host/port/dir） | 盒子上跑 `sudo tools/serve_service.sh install` |
| `lite-setup.service` | 脚本生成 | 盒子上跑 `sudo tools/setup_service.sh install` |

前三份只吃路径，所以用 `%h` 写家目录就够、能直接 scp；后两份要参数，**别 cp 快照**
（`tools/units/*.service` 只是 121/123 的实测快照，换端口/换机器要重新生成）。
两份 README：`helper/units/README.md`（语音/OCR 三份）、`tools/units/README.md`（serve/setup 两份）。

### 18.2 标准流程（开发机 → 盒子）

```bash
B=root@192.168.1.123                       # 121 同理
cd /home/quqiufeng/Desktop/lite

# ① 装 lite（新版落 $LITE_HOME，含 bin/ lib/ lua/ tools/ helper/）
./tools/release.sh && ./tools/build_arm64.sh --package --deploy 123

# ② unit 进系统（★ 这一步漏了，前面白装）
scp helper/units/{asrd,ttsd,ocrd}.service $B:/etc/systemd/system/
ssh $B 'systemctl daemon-reload && systemctl enable --now asrd ttsd ocrd'

# ③ 想要 8765 / 8080 也自启，再补脚本那两份
ssh $B 'cd /root/.local/share/lite && sudo ./tools/serve_service.sh install'

# ④ 验收：is-enabled + wants 软链 + 真就绪（asrd 冷启 ~19 s，别 sleep 5 糊弄）
ssh $B 'systemctl is-enabled asrd ttsd ocrd
        ls -l /etc/systemd/system/multi-user.target.wants/{asrd,ttsd,ocrd}.service
        systemctl is-active asrd ttsd ocrd'
```

模型不在时 `ocrd` 会被 `ConditionPathExists` 静默跳过，所以第 ④ 步看到 `inactive`
先查模型，再查日志。

### 18.3 三个坑（都踩过）

1. **`is-active` 不证明自启**：手工 `start` 的也 active。要看 `is-enabled` + wants 软链。
   121 曾经就是 unit 建了没 enable，等于手动开关，断电后 8765 空着等人 ssh 进去拉。
2. **换了 `$LITE_HOME` 路径，unit 全失效**：三份都是 `%h/.local/share/lite/...`。
   手工 `mv lite lite_bak` 再装新版，`%h/.../bin/asrd` 就指到没了的地方，
   `status` 报 `status=203/EXEC`。要么装回原路径，要么改 unit 再 scp。
   `ocrd` 最容易漏——它 `ExecStart` 里同时写了二进制和三个模型路径。
3. **`ocrd` 的 `ConditionPathExists` 会静默跳过**：模型不在时服务不启动也**不报错**，
   `status` 只显示 condition failed。看到这个先查 `/root/models/ocr/*.onnx` 在不在，
   别去翻 daemon 日志。

### 18.4 仓库副本与盒子原件的差异（刻意如此）

盒子原件（`/etc/systemd/system/*.service`）是**写死 `/root` 的老版**；
仓库副本换成 `%h` 后**字节不同**，但语义等价（`root` 的 `%h` 就是 `/root`）。
所以别拿 `md5sum` 对两边报「不一致」，用 `systemctl show ocrd -p ExecStart` 判生效值。

`zram-swap.service` 不进仓库：它跟具体内存大小绑（1.5G / zstd，见 §6.4），
新盒子按 §6 生成配置，不是拷文件。

## 十九、复盘后补的四刀（2026-11-30）

前一轮加的「模型多候选 + `SO_RCVTIMEO`」只在本机 `cc` 里试过一个文件，`asrd.c`
**其实编不过**——`file_ok()`/`pick_in_dirs()` 定义在文件后半段，`online_init()` 先用，
C99 当成隐式声明 `int()`，随后 `static` 定义直接报
`static declaration of 'file_ok' follows non-static declaration`。
教训照旧：**改完 C 就 `./helper/build.sh <那个目标>`，别只 `cc -c` 或只挑一个文件**。

### 19.1 修了什么

| 位置 | 问题 | 改法 |
|---|---|---|
| `helper/asrsrc/asrd.c:31` | 缺前置声明，整文件编不过 | 在 `online_init()` 前加 `file_ok`/`pick_in_dirs` 的 `static` 原型 |
| `asrd.c:315`、`ttsd.c:144` | `char cand[1200]` 往 1024 的 `buf` 里拷，`-Wformat-truncation` | 收到 1024，与调用方同宽 |
| `tools/package.sh:275` | 二进制 NEEDED `libonnxruntime.so`，`LITE_DIST_WITH_ORT` 默认 0 却把它剪了；包「成功」，装到盒子三守护全 exit-code | 交叉包编完逐个 `readelf -d` 核 NEEDED，缺库**直接 exit 1**；本机包只 WARN |
| `tools/install.sh` | 装完从不提 unit，语音/OCR 永远不可用且 `status` 看不出来 | 末尾打印 `helper/units/*.service` 的手装命令（仍**不自动**动 `/etc/systemd/system`） |

### 19.2 新自检长什么样

```
package: 不带 libonnxruntime（34MB）；要自足打包就 LITE_DIST_WITH_ORT=1
package: [FAIL] 这些二进制缺运行库（包里没有，目标机也没有同版本）：
  bin/ocrd → libonnxruntime.so
  lib/libocr_simple.so → libonnxruntime.so
         onnxruntime 缺失就加 LITE_DIST_WITH_ORT=1 ./tools/package.sh
```

白名单只有 glibc/libstdc++/libgcc（目标机必有），其余一律要求包内有实体文件。
`CROSS_PKG=1`（`WANT_MACHINE != HOST_MACHINE`，见 `package.sh:32`）才判失败——
本机包同机能从 `/usr/lib` 找到，硬失败只会挡住正常的本机打包。

### 19.3 为什么这条比「记得加变量」值钱

`LITE_DIST_WITH_ORT=1` 是个**容易忘的一次性口头约定**，忘了的表现是「打包成功、安装成功、
守护静默重启」，日志只有 `version 'VERS_1.28.2' not found`（§12.1 已踩过一次）。
把它变成打包期断言后，忘变量 = 打包当场红，不必等到盒子上三个服务全挂。

### 19.4 本轮验证

- `helper/build.sh asrd ttsd asrctl lite-rms libocr_simple` 本机全过（零 error，仅 `SherpaOnnxOfflineTtsGenerate` 弃用警告与 ORT `warn_unused_result` 噪声）
- 交叉包 `LITE_DIST_WITH_ORT=1` → 23M，`lib/sherpa/libonnxruntime.so` 34606912B
- 交叉包**不带** ORT → 退出码 1，正是上面那段 FAIL
- `./tools/test.sh` → `[unit] 1244 ok, 0 fail`；charts 379 ok

## 二十、交叉打包会把宿主 `.so` 混进 arm64 包（2026-11-30 补）

`package.sh` 的构建产物目录是 `BUILD_DIR="${LITE_BUILD_DIR:-$ROOT/build}"`（`tools/package.sh:13`），
`--build-dir` 这层选项**不存在**——`cross.sh` 只是把产物写进 `build-arm64/`，要不要用它由你显式给环境变量。
漏给的后果不是「编错」，而是**宿主 x86-64 的 .so 原样打进 arm64 包**：

```
cannot load liblite_cache.so; tried: /root/.local/share/lite/build/liblite_cache.so
  （架构 x86-64，本机 arm64）, …
```

打包、安装全绿灯（`install.sh` 只 `cp`，不读 ELF），盒子上一启动就死——连 `lite` 自己都起不来。
§19.4 里那个「23M」就是被污染的那份（正确体积 19M）；判别口径别用体积，用 e_machine。

### 20.1 修法：终局架构闸门

`tools/package.sh` 在所有 `cp` **之后**（`prune_foreign_helper_so "$DIST/lib"` 在 206 行只管当时已有的文件，
而 `lib/liblite_image.so` 327 行才拷进来）加一段 `CROSS_PKG=1` 的扫描：`bin/*`、`lib/*.so*`、`build/*.so*`
逐个读 ELF `e_machine`（非 ELF 跳过），不等于 `WANT_MACHINE` 就列出来并 `exit 1`，提示语直接给出
`cross.sh` + `LITE_BUILD_DIR=…/build-arm64` 两行。`helper/` 不在此列——那里的宿主 `.so` 本来就该剪。

### 20.2 本轮验证

- 故意用默认 `BUILD_DIR`（x86 的 `build/`）交叉打包 → 退出码 1，点名 `lib/liblite_image.so`、
  `build/liblite_cache.so`、`build/liblite_codesearch.so`、`build/liblite_html.so`（e_machine=62，目标 183）
- `./tools/cross.sh --arch arm64` → 五个 `.so` 全 e_machine=183
- `LITE_BUILD_DIR=$PWD/build-arm64 LITE_DIST_ARCH=arm64 LITE_DIST_WITH_ORT=1 ./tools/package.sh` → 19M，bin/lib/build 下 ELF 全 e=183
- 部署 123 后 `bin/asrd|ttsd|ocrd`、`lib/libocr_simple.so`、`lib/sherpa/libonnxruntime.so` md5 与本地产物逐一相同
- 盒子自检（serve + `POST /prompt`，agent 自己调工具）：OCR 6 框、ASR
  `Yuyin時別和文字轉語音都在正常工作`、TTS `engine=matcha voice=zh-baker rtf=0.88`
- `./tools/test.sh` → `[unit] 1244 ok, 0 fail`；charts 379 ok
