# lite

一个精简的 **native coding agent**：LuaJIT + libcurl + C，无 Node / Python / WebView / Electron。
骨架借 [Pi](https://github.com/badlogic/pi-mono)，DeepSeek 原生与缓存优先借
[Reasonix](https://github.com/esengine/reasonix)，工具行为借 [opencode](https://github.com/anomalyco/opencode)。

**跑在哪**：`x86_64` 是主场，`aarch64` / `armv7`（树莓派、Armbian 盒子、各种 ARM 小机器）
同样支持 —— 本机一条命令交叉编，不用在目标机上装 dev 包，见
[交叉编译](#交叉编译x86--arm64armv7)。**多台机器**也能一起用：每台常驻 `serve`，
master 用一份 TSV 并行派活，见 [分布式](#分布式多机派活)。

它把四件事当作硬约束，其余都围着这四条转：

| | 做法 | 换来 |
|---|---|---|
| 缓存优先 | system prompt 字节稳定；时钟/轮次拼在消息尾部；召回块只在每轮首次请求追加到**最末尾** | 前缀命中 ~97%，计费 miss 少 72% |
| 有界上下文 | 默认**丢弃优先**：超线从最新往回装，更老整条丢，缺什么 `recall` 召回 | 长会话不用摘要也不炸；`LITE_COMPACT=1` 才回到「先摘要」 |
| 本地记忆 | 每个目录一份 `mem.bin`（C + mmap 零拷贝），旧轮次不进 prompt | 丢了能查回来，跨会话、跨迭代 |
| 无框架依赖 | 工具就是 Lua 表；系统 `.so` 直接 FFI；缺能力自己编译；`/reboot` 自动重启拿新工具 | 加能力不引运行时；重启换新进程但会话/记忆不丢 |

## 快速开始

```bash
./tools/build.sh              # 编译 C（KV cache / image / x11）+ 检查 LuaJIT
./tools/release.sh            # 构建 + 打包 + 安装（源码安装把 lua/ 软链过来，改完重启即生效）
export DEEPSEEK_API_KEY=...   # 或写进 .env / ~/.config/lite/.env

./tools/run.sh --tui                          # TUI：改文件后自动弹两栏 diff（Ctrl+G 手动看），/session 选会话，/reboot [提示词] 自动重启并从那句接着干
./tools/run.sh --tui --thinking --reasoning-effort high
./tools/run.sh --wx                           # 微信模式起手：手机给「文件传输助手」发什么就执行什么（不必 #lite 前缀；= TUI 里敲 #微信模式）
./tools/run.sh --tui                          # 里敲 #wait 300 构建应该好了 → 300s 后把那句当用户消息交回（= 用户侧的 wait 工具，Esc 取消）
./tools/run.sh --once --json "解释这个项目"    # 无 UI 一轮，JSONL 事件
./tools/run.sh --recall "关键词"               # 查当前目录的本地记忆
./tools/run.sh --memory-export kb.jsonl        # 知识层导出成 JSONL（省略文件 / - 打 stdout）
./tools/run.sh --memory-import kb.jsonl        # 导入合并进当前目录 mem.bin（加 --dry-run 先看）
./tools/run.sh plugins --json                  # helper/ 插件清单 + 加载错误
./tools/run.sh serve --port 8765               # headless 服务端
./tools/run.sh attach --port 8765              # 任意终端/tmux tab attach
./tools/run.sh serve --wake 300 --task "检查 CI"  # 无人值守定时唤醒
./tools/serve_up.sh start                      # 常驻 0.0.0.0:8765 + 自监督循环（reboot/崩溃自愈）
./tools/run.sh setup --port 8080               # Web 初始化页：手机填 DeepSeek API Key 写 ~/.config/lite/.env
./tools/setup_service.sh install               # 把上面那个装成开机自启的 systemd 服务（盒子用）
./tools/cluster.sh --jobs 4 tasks.tsv          # 多机/多目录并行派活（TSV 一行一个槽，结果落盘）
./build_arm64.sh --package --deploy root@盒子   # 交叉编 arm64 → 打包 → 灌进盒子（x86 本机跑）
./tools/test.sh               # 依赖 + 单元 + CLI + TUI(tmux) 冒烟
```

调试与自观察：`--debug`（JSONL 记录 system prompt 与原始 response）、
`--tui --snapshot FILE`（整屏文本快照）、`state --json` / `sessions --json`。

配置优先级：flag → 环境变量 → `.env` → `~/.config/lite/config.lua` → 默认值。

## 工具

内置（schema 在 API `tools` 字段里，system prompt 只列名字）：
`bash` `lua` `web` `read` `ocr` `write` `edit` `resize` `native` `todo` `remember` `recall`。

- 输出统一 **头尾双端裁剪**（bash 32KB，其余 30KB）：只留头部会把编译报错/测试结论砍掉，模型只能重跑。
- 失败可自修：报错带原始参数 + `required` 键 + 退出码语义（124 超时 /126 不可执行 /127 未找到）；
  同一调用连续失败第 2 次起追加 `[this exact call has now failed N times]`，成功清账。
- `read` 支持文本/目录/图片，`paths` 数组一次读 N 个文件（图片一次一张）。
- `write` 有 `append=true`：长文档分段落盘，`write`(新建) → `write`(append) 循环，
  别指望一次请求写完（超 `LITE_MAX_OUTPUT_TOKENS` 会把参数 JSON 截断）。
- `bash` 异步执行，长命令不冻结 TUI，`Ctrl+C` 取消；`--approval ask|deny` 逐次确认。

随包插件（`./tools/run.sh plugins` 看本机实际加载）：

| 工具 | 作用 | 依赖 |
|---|---|---|
| `cgrep` | 多线程正则扫目录，出 `path:line: text` | 自带 C |
| `adb` | Android：screenshot/tap/swipe/text/open/shell/push | `adb` |
| `wechat` | 微信：搜联系人 → 进会话 → 发消息/文件 | X11 + libxdo + OCR |
| `uimap` | 视觉定位按钮并真点确认，产出坐标表 | 截图 + OCR |
| `usb` | 麦克风/音箱/摄像头：record/play/photo/video/volume | `ffmpeg`/`arecord`/`pactl` |
| `music` | 后台常驻 VLC 放歌，WebDAV 整库流播不下载 | `vlc` + `dbus-send` |
| `search` / `fetch` | DeepSeek 搜索 / URL → Markdown 正文 | `DEEPSEEK_API_KEY` |
| `tokens` | 每日 token 账本（prompt/completion/命中率） | 本地 `/agent/usage` |
| `pdftext` | 抽 PDF 文本 | 纯 FFI 直连 `libpoppler-glib` |
| `md2png` / `trending` | Markdown/GitHub Trending → 长图 PNG（无 Chrome） | `libmd4c` + 自带 `liblite_html` |
| `perfprobe` | 采样任意命令：叶帧 IP → maps → ELF 符号热榜 | `perf_event_open` + 自带 `helper/perfprobe.c` |

`perfprobe` 的两个坑写在 `helper/perfprobe.c` 头注释里，都属「看起来成功了其实全错」：
ET_EXEC 要过 `PT_LOAD` 把文件偏移换成 vaddr（否则整表 `[nosym]`），以及 `ok`/`stage`
只在失败时出现 —— Lua 里 `not 0` 是假，别用 `if not d.ok`。回归是
`tools/perfprobe_check.lua`（现场编 PIE / `-no-pie` 两个 fixture，接在 `tools/test.sh`）。

共享逻辑放 `helper/lib/`（子目录不参与发现，不会冒出多余工具）。

### 让模型自己造工具

缺能力先造，不降级。`native` 走三步：`build`（C/C++ → `helper/<name>-<ts>.so`）→
`run`（喂真实输入验边界）→ `wrap`（生成 `helper/<name>.lua` + schema，按名即调）。

```lua
-- helper/wordcount.lua：一个文件同时声明工具与实现
return {
  schema = { name = "wordcount", description = "统计词数",
             parameters = { type = "object", properties = { text = { type = "string" } },
                            required = { "text" } } },
  run = function(args) return tostring(#(args.text:gmatch("%S+"))) end,
}
```

只返回 `hooks`（`before_tool` / `after_tool` / `on_user_turn` / `on_compact` / `on_session_end`）
的插件不进工具列表，只当钩子；hook 抛错一律 fail-open。插件与 agent 同进程同权限，
跑不受信任的仓库用 `--no-plugins` 全关。

**清单冻结，派发动态**：schema 只在会话启动扫一次（前缀缓存的代价），但执行侧每次
`loadfile` 重读、`.so` 按清单重新 `ffi.load` —— 改插件立刻生效，新建插件按名可调，
下次会话才出现在 API `tools` 里。运行期试新代码用 `lua` 工具（子进程，默认 30s 超时）。

## 上下文与记忆

```
项目目录/mem.bin   mmap 数据（轮次 / 事实 / 工作态）   mem.idx   索引
```

- 命名空间：`/agent/knowledge/*`（本目录长期事实）、`/agent/session/<id>/*`（消息、摘要、todo）、
  `/agent/working/*`（wake 等运行态，不注入 prompt）。
- 每轮开始按当前输入召回一块 `<retrieved_memory>`，**追加到请求最末尾**（只影响请求，不写会话）；
  同一轮的工具循环不重复注入。
- 局部记忆：召回 query 用 ASCII 词 + 中文 bigram，短追问会拼上一轮 user 改善「继续/那个」。
- 每条消息镜像进 `/msg/<seq>`，只保留最近 `LITE_SESSION_RAW_KEEP`（200）条非 user 原文，
  user 永久保留；tool 结果入库截到 `LITE_TOOL_RESULT_CHARS`（8192）。更老的靠 turn 摘要和 `recall`。
- `mem.lock`：写实例持锁，`--recall` / `--memory-export` / `state` / `sessions` 只读不加锁，运行中也能诊断。
- 删除 `mem.bin` = 清空该目录记忆。

### 共享记忆库 `memdb/`（跨 agent）

`mem.bin` 是本机私有脑（按目录分、mmap + 独占写锁，第二个进程只能只读），
`memdb/` 是公共的一份：**一个目录、一个文件 `mem.shared.jsonl`，所有 agent 都往里面 append**。
不加锁、不合并、不覆盖——`O_APPEND` 单行写入原子，谁写的记在每行的 `o` 字段里。
冗余是设计选择——同一条事实被三个 agent 各写一遍很正常，去重和判断可信度是读的人的事。

```bash
export LITE_MEMDB_DIR=/srv/lite-memdb            # 指到共享盘（NFS/WebDAV 挂载点）就天然多机共享
export LITE_MEMDB_FILE=/srv/lite-memdb/mem.shared.jsonl   # 可选，单独指定那个文件
export LITE_AGENT_NAME=box-a                     # 可选，缺省 = <hostname>-<cwd 名>，只作署名
export LITE_MEMDB_SPLIT=1                        # 仅在多机 NFS 上用：退回每 agent 一个文件
./tools/run.sh --memdb                           # 有多少条、谁写的
./tools/run.sh --memdb-search "ollama 端口"       # 全库搜（ASCII 词 + 中文 bigram）
```

默认位置 `~/.local/share/lite-memdb/mem.shared.jsonl`（**安装目录之外**：
早先放在 `share/lite/memdb`，而 `tools/install.sh` 升级时 `rm -rf` 安装目录，
每次 release 都会把共享库清空——老路径的数据会一次性自动搬过来），
`cat`/`grep`/`git diff` 都行，人工改也不会坏（坏行读取时跳过）。

- `remember` 写完 `mem.bin` 后顺手 append 进共享库；`recall` 先给本地结果，
  再补最多 3 条 `shared@<origin>`（和本地重复的、自己刚写的都会先剔掉）。
- 写入靠 `O_APPEND` 单行原子性：40 个进程并发写同一文件，实测 200/200 行完好、无交织。
- 读到半行/坏行直接跳过，别人正在写的文件不会拖垮整次读取。
- 搬迁想用 SQL/全文索引再说；现在这套的定位是「便宜、能 grep、能 git diff、坏了只丢一行」。

### 记忆搬家（JSONL）

`mem.bin` 是 mmap 的二进制，还带指针偏移，不能跨机器/跨版本直接拷。要搬就过一遍 JSONL：

```bash
./tools/run.sh --memory-export                     # 只导 /agent/knowledge/，打到 stdout
./tools/run.sh --memory-export kb.jsonl --all      # 连 session/working 一起导
./tools/run.sh --memory-export kb.jsonl --prefix /agent/session/ --prefix /agent/knowledge/lite/
./tools/run.sh --memory-import kb.jsonl --dry-run  # 只报数，不落盘
./tools/run.sh --memory-import kb.jsonl            # 同 key 覆盖，逐行容错
```

- 行格式一行一条，可 `grep`、可 `git diff`、能手写：
  `{"k":"/agent/knowledge/lite/hand/edit","v":"纯文本","ttl":0}`，
  `v` 也可以是 `{"text":"...","tags":[...]}` 这样的表。
- 手写时 key 不带命名空间（直接写 `lite/hand/edit`）会自动补 `/agent/knowledge/`，
  否则落在根上，`recall` 和导出都扫不到。
- `ttl` 固定导 0：C 层没有剩余寿命查询，且值得搬的 fact 本来就该永久。
- 导入只写目标库，**不是**双向同步；`--dry-run` 报 `new/overwrite` 数，出错行进 stderr 不影响其余行。
- 语义回环稳定：导出 → 导入 → 再导出，内容一致（表内键序可能不同）。

上下文预算默认 `LITE_CONTEXT_CHARS=120000`（**整条请求**的字符数：system + digest + 尾巴 + 工具 schema 都算在内）：
跨过触发线（预算 85%）就从最新往回装窗口、
更老的整条丢，`session.messages` 和记忆一条不删 —— 「压缩」在这里只是缩小发出去的窗口。
`LITE_COMPACT=1` 恢复三段式摘要（稳定前缀 / 结构化 digest / 近期原文尾巴）。
`/compact` 手动把窗口滑到 `budget*LITE_KEEP_RATIO`。
模型也能自己点名收一遍：`compact` 工具（`keep_turns` 逐字保留几轮 user、`note` 写「别丢什么」）走的是同一条
fold→digest 路径，一样不动 `session.messages` 和记忆；进程外没有 stream、或上次压完一条消息都没多时直接拒绝，
不造假摘要（`lua/core/agent.lua:compact_now`）。
摘要后**仍然**超线时不再「再压一次」赌运气，而是重建窗口：按
`min(context_chars, (context_window - reserve)/tok_per_char) × 0.6` 算出目标、扣掉
system/schema 固定成本、解除 sticky 前沿，逐档减半直到这条请求真装得下
（退到最后一档仍保底「最后两条 + 本轮 user」）。见 `lua/core/agent.lua:rebuild_window`。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `DEEPSEEK_API_KEY` | — | 必需 |
| `DEEPSEEK_BASE_URL` | `https://api.deepseek.com` | API 地址 |
| `DEEPSEEK_MODEL` | `deepseek-flash` | 模型 |
| `LITE_ENV_FILE` | 自动探测 | `.env` 路径；`/dev/null` 全关。顺序：cwd 向上 12 级 → `~/.config/lite/.env` → `$ROOT/.env`，已设变量优先 |
| `LITE_CWD` | 当前目录 | workspace |
| `LITE_MAX_TURNS` | 256 | 单次循环上限 |
| `LITE_TEMPERATURE` | 0 | 采样温度 |
| `LITE_THINKING` / `LITE_REASONING_EFFORT` | — | thinking 开关 / `high`·`medium`·`low` |
| `LITE_MAX_RETRIES` | 2 | 429/5xx/网络错误重试次数 |
| `LITE_HTTP_LOW_SPEED_TIME` | 120 | 无数据超时秒数：连续这么久没有任何字节就断（`CURLOPT_LOW_SPEED_*`，实测触发点约为此值 +2s）。`CURLOPT_TIMEOUT` 管总时长，挡不住服务端半开导致的干等。`0` 关掉 |
| `LITE_CONTEXT_CHARS` | 120000 | 整条请求的字符预算（含 system/digest/schema） |
| `LITE_CONTEXT_TURNS` | 16 | 摘要尾巴的 user 轮数上限 |
| `LITE_CONTEXT_WINDOW` | 64000 | 模型窗口 tokens（算触发线与 output limit） |
| `LITE_RESERVE_TOKENS` | 8192 | 预留输出 tokens |
| `LITE_MAX_OUTPUT_TOKENS` | 8192 | 单次输出上限；超限时工具参数 JSON 会被截断（报错里带 `finish_reason=length`，按截断处理而不是当成模型写错 JSON） |
| `LITE_TOKEN_BUDGET` | 0 | 会话 token 预算，0 不限 |
| `LITE_COMPACT` | 0 | `1` = 先摘要（有三段式 checkpoint），默认丢弃优先 |
| `LITE_KEEP_RATIO` | 0.6 | 丢窗口时保留比例（0.3~0.95） |
| `LITE_BUDGET_HINT` | — | `1` 在尾部块里播报剩余预算（默认关，纯噪声） |
| `LITE_AUTO_DIFF` | 1 | `edit`/`write` 改完文件自动弹两栏 diff（`0` 只留 Ctrl+G 手动看） |
| `LITE_TUI_MEM_NOTICE` | — | `1` = 召回命中在 transcript 里留一行 `memory: N hits · key, ...`（默认静音，状态栏也不再显示 `hit:N`） |
| `LITE_TUI_MEM_VERBOSE` | — | `1` = 上面那行再展开成 key + 正文摘要（要配合 `LITE_TUI_MEM_NOTICE`） |
| `LITE_MEMORY_MB` | 100 | `mem.bin` 容量 |
| `LITE_MEMORY_FLUSH` | 30 | 落盘间隔（秒） |
| `LITE_RECALL_STAT_SEC` | 10 | 召回计数器落盘节流（秒）；`lite state --json` 的 `recall` 字段读的就是这份 `/agent/working/recall_stat` |
| `LITE_TUI_RECALL_STAT` | — | `1` = 状态栏显示 `rc:注入/丢弃/跳过`（默认不显示，每轮变的数字是噪声） |
| `LITE_MEMORY_DIR` | — | 覆盖 `mem.bin` 所在目录 |
| `LITE_SESSION_RAW_KEEP` | 200 | 保留的最近非 user 原文条数 |
| `LITE_TOOL_RESULT_CHARS` | 8192 | tool 结果入库截断 |
| `LITE_INSTRUCTIONS_FILE` | 自动探测 | 显式指定指令文件；`/dev/null` 禁用。不设时从 cwd 逐级向上找 `AGENTS.md`/`CLAUDE.md`/`.lite/instructions.md` |
| `LITE_INSTRUCTIONS_FALLBACK` | 1 | 项目层找不到时兜底 `$LITE_ROOT/AGENTS.md`；`0` 关闭（临时目录/回归测试省前缀 token） |
| `LITE_INSTRUCTIONS_CHARS` | 20000 | 指令文件截断 |
| `LITE_READ_DIRS` | `$TMPDIR:/tmp:/var/tmp` | 额外允许只读图片的目录 |
| `LITE_JSON` | — | `1` 等价 `--json` |
| `LITE_APPROVAL` | auto | `auto` / `ask` / `deny` |
| `LITE_SANDBOX` / `LITE_SANDBOX_NET` | — / 1 | bwrap bash 沙箱 / 沙箱内网络 |
| `LITE_JOB_DIR` / `LITE_JOB_MAX` | `$TMPDIR/lite-jobs` / 3600 | `bash background=true` 的日志与退出码目录（两天前的自动清）/ 后台任务硬上限秒，超时 exit 124 |
| `LITE_BASH_MAX` | 600 | 前台 `bash` 的 `timeout` 参数上限秒（默认 120，模型自己点名时长时夹到这个值，夹了会在结果里说出来） |
| `LITE_LAN_IP` / `LITE_BOX_LAST` / `LITE_TV_LAST` | 自动 / 125 / 110 | 盒子与电视的地址是**现拼的**：本机网卡 IP 前三段 + 末段号（`helper/lib/lanip.lua`，排虚拟网卡）。换网段不用改任何东西；`LITE_LAN_IP` 直接指定本机地址 |
| `LITE_BOX_HOST` / `LITE_BOX_USER` / `LITE_BOX_KEY` / `LITE_TV_HOST` | — / root / `~/.ssh/id_ed25519` / — | 整串覆盖：盒子 ssh 目标与登录参数（裸 IP 走不到 ssh config 别名里的 `User`/`IdentityFile`，所以显式带上）、电视 `ip:5555`。看当前拼成什么：`box{action="net"}` |
| `LITE_PLUGINS` | 1 | `0` 关闭插件与 hook |
| `LITE_DEBUG_LOG` | — | JSONL 调试日志 |
| `LITE_SERVE_PORT` | 8765 | serve/attach 默认端口 |
| `LITE_WAKE_SEC` / `LITE_WAKE_TASK` / `LITE_WAKE_TASK_FILE` / `LITE_WAKE_MAX` | — / — / `.lite/wake.md` / 0 | 定时唤醒 |
| `LITE_DISPLAY` / `LITE_SHOT_DIR` | `:0` / 临时目录 | X11 截图目标显示 / 落盘目录 |
| `LITE_OCR_LIB` / `LITE_OCR_MODELS` / `LITE_ORT` | `third_party/ocr/...` | OCR 库、模型、onnxruntime（都不给就自动找：`<root>/lib`、`/usr/lib`；模型再找 `<root>/models/ocr`、`$HOME/models/ocr`、`/data/models/ocr`、lib 的邻居、`/opt/desktop/models`） |
| `LITE_OCR_DESKTOP` | `/opt/desktop` | arm64 盒子桌面套件根，**只借它的 `models/`**：`libocr_simple.so` 用仓库 `helper/ocrsrc/ocr_simple.c` 交叉编的那份随包发（`package.sh` 的 `libocr_simple` 目标），不碰盒子套件的 `.so` |
| `LITE_VOICE_MIC` / `TAIL` / `MIN` / `CHUNK` / `GATE` / `AUTO_SEND` | `default` / 1.5 / 2 / 20 / -38 / 1 | 语音：设备、尾静音秒、最短、最长、静音门限 dB、转写完是否自动发 |
| `SENSEVOICE_BIN` / `_MODEL` / `_LANG` / `_THREADS` | `/opt/SenseVoice.cpp/bin/sense-voice-main` / `/data/models/sense-voice-small-q4_k.gguf` / auto / 4 | ASR CLI 与权重（固定 CPU） |

## 依赖

**随包自带**：LuaJIT、cjson、`liblite_cache.so`（C KV cache）、`liblite_image.so`
（PNG/JPEG/WebP 解码+缩放）、`liblite_capture.so`（X11 截图）及它们的非 libc 依赖。

**需要系统提供**：`libcurl`（否则无法调 API）、`libX11`/`libxdo`（否则无截图与鼠标键盘）、
OpenMP 运行库（否则 KV cache 加载失败）。`./tools/check_deps.sh` 逐项检查。

**可选，默认不打包**：OCR 与语音输入，不装只影响对应工具，其余功能一行不少。

| 组件 | 体积 | 默认 | 拷到哪里 |
|---|---|---|---|
| PP-OCRv4 模型（det + rec + 字典） | 14.8 MB | ❌ | `dist/lite-linux-<arch>/models/ocr/` |
| onnxruntime CPU 版 | 22 MB | ❌ | `dist/lite-linux-<arch>/lib/` |
| onnxruntime GPU 版 | 26 MB | ❌ | 同上 |
| `libonnxruntime_providers_cuda.so` | 329 MB | ❌ | 同上（仅 GPU；永不打包） |
| `ffmpeg` + SenseVoice.cpp CPU + gguf | — | ❌ | 系统包 + `/opt`、`/data`，只调外部 CLI |

> CPU/GPU 核心库都这么大是因为 `.text` 里 17.4 MB 是 MLAS 算子 kernel 矩阵（每算子 × dtype
> × 指令集一份），跟 CUDA 无关；GPU 版只多 3.2 MB，真正的大头是 329 MB 的 CUDA provider。

```bash
# OCR：拷模型和 onnxruntime 进 dist（真拷贝，dist 可整体搬走）
cd dist/lite-linux-*   # x64 机器上即 lite-linux-x64；aarch64 上是 lite-linux-arm64
./tools/ort_link.sh models /path/to/lite/third_party/ocr/models/ocr
LITE_ORT_PREFER=cpu ./tools/ort_link.sh copy
./tools/ort_link.sh status
# 单张小图 CPU 更快（0.80s vs GPU 2.41s，GPU 每次都要建 CUDA 上下文）；
# 想随包分发：LITE_DIST_WITH_OCR=1 LITE_DIST_WITH_ORT=1 ./tools/package.sh（包体 3.3M → 27M）

# 语音：系统装 ffmpeg + pulseaudio-utils，编 SenseVoice.cpp（CPU），下 gguf 模型
./tools/lua.sh -e 'local v=require("core.voice"); print(v.available())'
```

### 语音 / OCR 常驻服务（sherpa-onnx 后端）

盒子上的语音与 OCR 走**常驻进程 + unix socket**，模型只加载一次（Matcha TTS 首次加载 18s，
每次重载无法接受）。源码全在仓库，二进制不进仓库：

```bash
./helper/build.sh                    # 全部：asrd asrctl lite-rms ttsd libocr_simple ocrd
./helper/build.sh asrd ttsd          # 挑组件
BIN=/tmp/b LIB=/tmp/l ./helper/build.sh asrctl   # 编到别处试
sudo cp helper/units/*.service /etc/systemd/system/ && sudo systemctl enable --now asrd ttsd ocrd
```

| 组件 | 产物 | 链路 |
|---|---|---|
| `asrd` + `asrctl` | `$LITE_HOME/bin/{asrd,asrctl}` | sherpa-onnx SenseVoice（离线）+ zipformer（流式）；`ASR_SOCK` 默认 `/run/asrd.sock` |
| `ttsd` | `$LITE_HOME/bin/ttsd` | Matcha zh-baker；客户端 `helper/ttssrc/ttscli.py`，`TTSD_SOCK` 默认 `/run/ttsd.sock` |
| `lite-rms` | `$LITE_HOME/bin/lite-rms` | 每帧算 RMS，VAD 门限用（纯 libc，越小越好） |
| `ocrd` + `libocr_simple.so` | `$LITE_HOME/bin/ocrd`、`lib/libocr_simple.so` | PP-OCRv4 + ORT；`lua/ffi/ocr.lua` 走 `/run/ocrd.sock`（`LITE_OCR_SOCK` 可改） |

**模型侧入口只有一个插件 `voice`**（`helper/voice.lua`，实现下沉 `helper/lib/voice_{asr,tts}.lua`）：

```bash
./tools/run.sh --once --json '{"tool":"voice","args":{"action":"asr","path":"/tmp/a.wav"}}'
# action=asr(路径/录音) | tts(文本→出声) | list(列声音) | fix(改完 ocr 绑定后热加载)
```

- 路径一律从 `$HOME`/`$LITE_HOME` 推（`helper/lib/paths.lua`），unit 里用 `%h`，**没有 `/root` 硬编码**。
- 依赖：`$LITE_HOME/lib/sherpa`（sherpa-onnx 运行库）+ 一个 onnxruntime，**必须与
  `libsherpa-onnx-c-api.so` 编进去的符号版本一致**（apt 的 1.21 在 dlopen 阶段 SIGILL；
  版本对不上是链接期就炸 `undefined reference to OrtGetApiBase@VERS_1.28.2`）。查法：
  `readelf -V <sherpa>/libsherpa-onnx-c-api.so | grep VERS_`，再挑同号那份 ORT。
- 模型下载：`helper/scripts/matcha_get.sh`、`melo_get.sh`（`LITE_MODELS` 可改根目录）。
- 踩过的坑：`build.sh` 一律先编到 `/tmp/*.new` 再 `mv`（`cc -o 目标` 会先删旧二进制，链接失败就没得救）；
  `ocrd` 必须把 `ocr_simple.c` 一起编（否则 `undefined reference to ocr_simple_create`）。
- **运行期不靠环境变量找库**：`asrd`/`ttsd`/`ocrd` 带 `RUNPATH $ORIGIN/../lib/sherpa:$ORIGIN/../lib`，
  `libocr_simple.so` 带 `$ORIGIN:$ORIGIN/sherpa`。unit 里那份 `LD_LIBRARY_PATH` 只是兜底，
  真正生效的是 rpath——所以 `<app>/bin` + `<app>/lib/sherpa` 摆对就能跑，与谁 exec 它无关。

**打包（交叉编 + 装进包）**：`tools/package.sh` 会调 `helper/build.sh` 把六个产物交叉编到
`dist/lite-linux-arm64/bin/`（不是从别处拷现成二进制），运行库进 `lib/sherpa/`；
顶层 C 插件（`helper/*.c`，如 `cgrep`/`perfprobe`）由 `tools/cross.sh` 用同一套工具链交叉编进
`helper/<name>-<ts>.so` + 清单，目标机 `ffi.load` 即可用，**不用再上板子 `cc`**：

```bash
./build_arm64.sh --package --deploy root@<盒子>   # 常规（自足，含 ORT）；sysroot 自动探
                                                  # ~/arm64-sysroot-236 → ~/arm64-sysroot
./build_arm64.sh --package --no-ort               # 瘦包：目标机自备 libonnxruntime
```

`build_arm64.sh --package` **默认把 34MB `libonnxruntime` 一起打进去**（sysroot 里有才带）：
`asrd`/`ttsd`/`ocrd` 三个守护全都 `NEEDED` 它，安装又是 `rm -rf` 重铺 `<app>`——手工摆在
`<app>/lib` 的那份会被清掉，**别指望 cp 一次就永久有效**；不带就是装完守护起不来
（`cannot open shared object file: libonnxruntime.so`）。所以要瘦包必须显式 `--no-ort`，
由目标机自备（`/usr/lib` 或 `<app>/lib`）。直接用 `tools/package.sh` 时开关仍是
`LITE_DIST_WITH_ORT=1`（`package.sh` 自己的默认值没动，窄接口优先）。

**本机（x86_64）打全包**：`package.sh` 找运行库的判据是「`$VOICE_LIB_DIR` 里**同时**有
`libsherpa-onnx-c-api.so` 和 `libonnxruntime.so*`」，而本机这俩通常分在两处（sherpa 在
`/opt/sherpa-onnx/lib`，ORT 在 `/usr/local/lib`，且后者未必是对得上的版本）：

```bash
LITE_VOICE_LIB=/opt/sherpa-onnx/lib \                       # 它自带同源的 libonnxruntime.so
LITE_ORT_INC=/path/to/ort/include \                        # 只要 onnxruntime_c_api.h 那层
LITE_DIST_WITH_ORT=1 LITE_DIST_MAX_FILE_MB=32 ./tools/release.sh
```

- 少了这份运行库，**本机包只打一条 `[WARN]` 就降级**（`bin/` 只剩 `asrctl`/`lite-rms`），
  交叉包则是硬 `[FAIL] exit 1`——所以本机更容易「看起来打包成功、装完没有 asrd/ttsd/ocrd」。
- `LITE_DIST_WITH_ORT=1` 是自足的前提（三个守护全 `NEEDED` 它），代价是包从 20M 涨到 ~39M，
  而且是**两份** ORT（`lib/` 给 lite 自己 OCR、`lib/sherpa/` 给守护）；`LITE_DIST_MAX_FILE_MB=32`
  用于放行 16M 体积闸门。胖包只适合本机自用，发盒子仍走 `build_arm64.sh --package`。
- OCR 模型不必进包：`LITE_OCR_MODELS=/data/models/ocr` 指过去即可。

**构建期**：gcc / cmake / pkg-config / OpenMP、`libpng` `libjpeg` `libwebp` 开发包。

### 交叉编译（x86 → arm64/armv7）

不改本机 apt 源、不装 multiarch：从同架构的目标机 `rsync` 一份 sysroot 过来即可。

```bash
# 一键：拉 sysroot → 交叉编 .so（逐个 od 验 e_machine=183）→ 打包 → 灌目标机
./build_arm64.sh --fetch-sysroot root@<盒子>            # 只要 .so，不打包
./build_arm64.sh --clean --package --deploy root@<盒子> # 编 + 打包 + 覆盖安装
./build_arm64.sh --arch armv7                          # armv7
./build_arm64.sh --lua-only --deploy root@<盒子>         # 只改了 Lua：跳编译，2s 送 *.lua 再按需重启 serve
```

**交叉包不带 LuaJIT 解释器**：`--deploy` 会自己补。它先看目标机 `command -v luajit`，有就只报版本，
没有就 `git archive` 从 `third_party/luajit` 取已签入的源码（261 文件 / 1.19MB）scp 过去，在目标机上
`make -j` + `make install PREFIX=/usr/local`（H618 上约 2-3 分钟，含 `share/luajit-2.1/jit/*.lua`，
`require("jit.v")` 要用），装完验 `command -v luajit` + `luajit -v`。目标机缺 `make`/`cc` 或不 root 且
不能 `sudo -n` 时直接报错退出并给命令，不静默跳过。
不是架构问题——`e_machine` 校验挡得住 x86 混进 arm64 包——是 **glibc 符号版本**：交叉编出的二进制
链的是 build 机的 glibc（`GLIBC_2.34` 这类），目标机 glibc 更老时连 exec 都进不去
（`version 'GLIBC_2.34' not found`），`lite --version` 直接起不来。`tools/lite-lua` 在
`third_party/luajit/src/luajit` 缺失时会退到 PATH 上的 `luajit`，所以装完能跑就行。
同架构打包（宿主 == 目标，`dist/lite-linux-x64`）照旧带上本机那份。

`--lua-only` 只搬 `.lua`（`lua/` + `helper/`，排除 `app_*_map.lua`），**不搬 `.so`/`.json`**：源码树里
`helper/*.so` 是本机 `native` 在**宿主**上编的 x86 二进制，目标机那份是 arm64 的，整目录同步会覆盖成
「加载成功、一调用就 `attempt to call field 'call' (a nil value)`」（加载期不查架构，调用期才炸）。搬完
逐个 md5 对账，`/health` 空闲才重启 serve
（清单启动时扫一次并 memo，不重启新插件进不了模型）。

`build_arm64.sh`（软链到 `tools/build_arm64.sh`）是门面，重活仍在 `tools/cross.sh` + `tools/package.sh`，
也可以按原样分步跑：

```bash
# ① 造 sysroot（在目标机上或 ssh 拉，约 2GB；litehtml/gumbo 一并带上，断链软链要重指）
rsync -a --delete root@<盒子>:/usr/ $HOME/arm64-sysroot-236/usr/
rsync -a root@<盒子>:/opt/litehtml $HOME/arm64-sysroot-236/opt/    # 源码树要 /opt/litehtml 才能编
ln -sfn src/include $HOME/arm64-sysroot-236/opt/litehtml/include

# ② 交叉编原生库（产物进 build-arm64/，逐个 od 验 e_machine=183）
LITE_SYSROOT=$HOME/arm64-sysroot-236 ./tools/cross.sh --clean        # --arch armv7 走 cmake-armv7.cmake

# ③ 交叉打包 + 灌目标机（install.sh 认 tarball 是现成产物，不会二次打包）
LITE_BUILD_DIR=$PWD/build-arm64 LITE_DIST_ARCH=arm64 LITE_SYSROOT=$HOME/arm64-sysroot-236 ./tools/package.sh
scp dist/lite-linux-arm64.tar.gz root@<盒子>:/root/ && ssh root@<盒子> '
  cd /root && rm -rf lite-linux-arm64 && tar xzf lite-linux-arm64.tar.gz && ./lite-linux-arm64/tools/install.sh'
```

坑：跨架构**不能用 `ldd`**（foreign `.so` 只报 `not a dynamic executable`，依赖全空 →
liblitehtml/gumbo 漏打包），package.sh 改成静态读 `DT_NEEDED` 再在 `$LITE_SYSROOT` 按名解析；
仓库 `third_party/cjson/.../cjson.so` 是 x86 二进制，package.sh 按目标 `e_machine` 校验后
改取 sysroot 里的系统副本；`tools/_arch.sh` 必须在包内（`install.sh` 第一行就 source 它）。

## 分布式（多机派活）

一台 master + N 台 slave，slave 只负责**跑**（`serve` 常驻），编和打包留在 master 或指定一台
有源码树的 slave 上。两条派活通道，按「要不要一直在线」选：

| 通道 | 适用 | 命令 |
|---|---|---|
| 一次性并行 | 批处理、跑完就收（结果落 `<out>/<task>.{jsonl,rc,sec}`） | `tools/cluster.sh --jobs 4 --out out tasks.tsv` |
| 长驻 | 远端一直在线，随时插话/attach 接管 | 目标机 `serve_up.sh start`，master `curl -X POST :8765/prompt` |

`tasks.tsv` 一行一个**槽**（槽 = 一台机器上的一个 work dir；同目录两个 lite 会抢 `mem.lock`，
所以并发度 = 机器数 × 每台目录数，不是进程数）：

```
# box            dir                      prompt                      task
123               /root/work              跑一遍 tools/test.sh        t1
121               /root/lite              ./tools/build.sh            t2
local             /home/me/proj           修 lint                     t3
```

`box` 给 `local` 或 `-` 就在 master 本机跑；`ssh` 目标写在 `~/.ssh/config` 里即可。
退出码 0 = 全 ok / 1 = 有任务失败 / 2 = 用法错误，能直接进 CI。
判远端闲置用 `lite serve --probe HOST:PORT`（采样 3 次；**单次采样不当判决**，退出码
0=`wake` 3=`busy` 4=`unreachable` 5=`unstable`）。

原理、sysroot 细节、两台盒子的实测账本、踩坑记录见 **[arm64.md](arm64.md)**（交叉编译 + 部署 + 集群全流程）。

## 状态

P0 基础设施 · P1 无 UI agent · P1.5 上下文记忆 · P2 TUI · P3 serve/attach · 插件与自扩展 ·
**arm64/armv7 交叉编译** · **多机集群派活** 全部落地。
未做：无人值守下的完整审批/沙箱收口、上下文逐轮曲线落 KV。

设计取舍见 [design.md](design.md)；开发/测试规范与插件细节见 [AGENTS.md](AGENTS.md)；
动态追踪子系统（trace）的原理/依赖/能力边界见 [trace.md](trace.md)。

**用 lite 这套体系开别的项目**（同样必须遵守，不是 lite 私有）：
`./tools/newproject.sh <目录> --name <名字>` 生成可跑骨架（LuaJIT FFI + Lua 编排 + C 内核 +
唯一 .so 解析点 + `see.lua` 定位截图 + `test.sh` 三层验收），规范全文
[templates/PROJECT_STANDARD.md](templates/PROJECT_STANDARD.md)；
`./tools/newproject.sh --refresh-ffi` 把最新 `lua/ffi/{x11,xdo}.lua` 自包含对刷进模板。

## 参考

- Pi <https://github.com/badlogic/pi-mono> · Reasonix <https://github.com/esengine/reasonix>
  · opencode <https://github.com/anomalyco/opencode>
