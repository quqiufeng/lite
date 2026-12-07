# AGENTS.md — lite

**lite = 会改自己的 agent 外壳**：`lua/` 提供循环/工具/记忆/TUI/serve，机器提供 shell/编译器/`.so`/X11。
本文件只写「每次都要遵守的规则和入口」，**不是教程**：原理见 `design.md`（D1–D10），用法见 `README.md`，
细节看代码头注释。**体量要求 ≤20000 字节，这是我们自己的约定，不是代码限制**：`prompt.lua:read_capped` 只按
`LITE_INSTRUCTIONS_CHARS`（默认 20000）在尾部静默截尾——超了不报错、不拦你，只是尾巴悄悄消失。
约定这么定是因为它**每轮都进 prompt**，字节成本由所有请求分摊。加内容前先问「能不能挪进
README/design.md/头注释」。

**能力 = `bash`/`web` + 编译器 + FFI + `native`**，内置工具只是常用快捷键，不是上限。缺能力先造，别降级。
**代码是唯一真相**，注解落后顺手修。上下文有界（旧内容靠 `recall`），同目录只允许一个写实例（`mem.lock`）。

## 1 铁律

MUST：改代码后 `./tools/test.sh` 通过；依赖变更同步 `tools/check_deps.sh` 与 README；C ABI/FFI 同步
`lua/ffi/*`；UI 用 `tmux capture-pane` 或 `--tui --snapshot` 验收；引用写 `file:symbol`，结论标
`[static]`/`[verified]`；commit 用 `feat/fix/style/docs/chore(scope): …`，**只在用户明确要求时** commit/push。

MUST NOT：`python`/`sed -i` 改仓库文件（用 `edit`/`write`）；Chrome/WebView/CEF/Electron；起
`xdotool/wmctrl/import`（用 `lua/ffi/xdo.lua`）；`systemd --user`；`pkill -f`；把 API Key 或 `$ROOT/lib`
写进仓库或 `LD_LIBRARY_PATH`。

**密钥只活在环境变量里**：读 `os.getenv`，缺 key 时报变量名并指向 `~/.config/lite/.env`；不 print key、
不拼进命令行（`ps` 可见）、仓库里无 `sk-` 字面量。注入顺序见 README「环境变量」。

## 2 代码地图

| 位置 | 内容 |
|---|---|
| `lua/core/`、`lua/main.lua` | agent 循环、工具派发、记忆、prompt、session、compact、web、serve |
| `lua/tui/`、`lua/gui/`、`lua/charts/`、`lua/trace/` | 终端界面、SDL2 GUI、SVG 图表卡、纯 LuaJIT 动态追踪 |
| `lua/ffi/` | C 库绑定；`libfind.lua` 是 `liblite_*.so` 唯一解析点 |
| `src/` | `cache` `codesearch` `html` `image` `storage` `utils` `x11`：重活实现 |
| `helper/` | 模型自造插件（`.lua` + `native` 编的 `.so`），发现只认这里 |
| `tools/` | 人的脚本：build/test/run/release/package/cluster/see…（**不当插件加载**） |
| `templates/` | 体系出口：规范 + 可跑骨架；`tools/newproject.sh` 起项目 |

`lua/ffi/x11.lua`+`xdo.lua` 是**自包含单文件**（只用 FFI + 系统 libX11/libxdo），可整对拷走。

## 3 命令

```bash
./tools/build.sh        # 编 C（src/**）
./build_arm64.sh        # 交叉编 arm64（--clean/--package/--deploy/--fetch-sysroot/--lua-only）
./tools/test.sh         # 全量回归
./tools/release.sh      # build + package + install（跑安装版必须它，见 §5）
./tools/run.sh          # TUI：--once/--tui/--readonly/--gui/state/sessions/serve/attach
./tools/run.sh --once --json "prompt"                          # 单轮（脚本/集群用）
./tools/run.sh --memory-export|import kb.jsonl [--all] [--prefix P]  # 记忆 ⇄ JSONL（省略路径=stdout）
./tools/run.sh plugins [--json]                                # 插件清单 + 加载错误
./tools/cluster.sh [--dry-run] [--jobs N] [--out DIR] tasks.tsv # 并行派活
./tools/evals.sh [--filter P] [--repeat N] [--json]           # 轨迹评测（真模型，花钱；不进 test.sh）
```

- **`cluster.sh`**：一行一槽 `<box>\t<dir>\t<prompt>[\t<task>]`，`local`/`-` 跑本机；并发度 = 槽数
  （`mem.lock` 定上限）；退出码 0 全 ok / 1 有任务失败 / 2 用法错误。字段与产物格式见其头注释。
- **TUI 快捷开关**（`submit()` 先拦，不进模型）：`#语音模式`；`#微信模式`（`lite --wx` 起手同效）拉/收
  进程外的「文件传输助手」轮询（`lua/tui/wxmode.lua` + `helper/wechat_watch.lua`），手机发什么就执行
  （默认全收，不必 `#lite`；**图片/文件/视频不处理**，判据见 `helper/lib/wx_watch.lua:is_media`；
  `#退出` 原样透传给主进程，开着状态栏亮 `WX`）；**输入框空时 Tab** 写 `cwd/.plan` 进只读模式，再按删掉退出，
  放行清单见 `helper/plan.lua` 头注释。**终止模式 = 整行 `#退出`（人）或调 `modes` 工具（模型）**：
  关闭命令只有这一条，`#退出微信模式`/`#终止`/`#关闭` 都已去掉；`modes {}` 全关，
  `modes {"mode":"wx"}` 单关，认 `wx/voice/all`；
  有模式开着时 `runtime_block` 每轮把这句（开的是什么 + 用哪个参数关）写进上下文，别自己
  `bash` 去 kill 轮询进程。两条入口共用 `tui/loop.lua:close_modes`，名字表 `core/modes.lua`；
  无 TUI（`--once`/serve）时直说关不了。**`modes` 只管关，没有 `result`/`note`**：收工与否模型自己判断。
- **等一件现在还没好的东西 = `wait` 工具，不是 `bash sleep`**（真阻塞、不占 turn、Esc/Ctrl+C 中断；
  默认 300s、上限 `LITE_WAIT_MAX` 600s，夹了会说出来）。**用它不必等人敲命令**：跑几分钟的编译/测试/
  转码、`background=true` 起的长活、盯 serve 日志或远端盒子（ssh/`sdb` 轮询）、等文件/端口出现——先
  `bash` 看现状，没好就 `wait` 一片，醒来接着看，好了一句话收工。判据：**后面还有一步要看/要做、只是
  现在还没结果**；跑完就没有下一步的，前台一次跑完更省（别拿它当 sleep）。`task` 写清在等什么（每片
  回显防忘），`prompt` 写清醒来查什么、什么算好。人敲 `#wait [秒] [那句话]` 是同一工具的**发起人版本**
  （`lua/tui/waitcmd.lua`）：`submit()` 先拦、不发模型，只记到期时间，到点把那句当**用户消息**交回
  （`[#wait] 已等 Ns 醒来…`，busy 进 queue 不打断），状态栏 `wait:Ns`，Esc/Ctrl+C 取消，**不落盘 →
  退出/`/reboot` 即消失**；秒数与回显复用 `wait_sec`/`wait_result(...,"#wait")`，别另写一套。
- **窗口主动收 = `compact`**：只缩发出去的窗口，消息/记忆不删；无 stream 直拒。
- **HTML→PNG 三件套**走 `build/liblite_html.so`，与 `liblitehtml.so.0`/`libgumbo.so.0` 同目录靠 `$ORIGIN`：
  源码树要 `/opt/litehtml` 才能**编**，安装版不必也能**跑**；缺库别误读成「liblite_html 没编译」。
- 工具输出 ≤32KB 头尾双端裁；`read` 文本限 workspace，图片可读 `$TMPDIR:/tmp:/var/tmp`，多文件用
  `paths`；**短命令（ls/git/grep/单次检查）直接 `bash` 前台跑，别套 background**——套了只多一轮往返；
  `bash` 前台默认 120s 超时（exit 124），已知时长用 `timeout`（上限 `LITE_BASH_MAX` 600s）；
  不知多久的长活（编/测/转码/服务）才 `background=true`：nohup+setsid 拉走、立刻回 pid + 日志/rc
  路径，跨轮继续；上限 `LITE_JOB_MAX`(3600s)（跑着就要 `wait` 盯）。TUI `Ctrl+C` 取消。回归测试先 commit 出 FAIL 再修。
- `finish_reason: length` = 撞 `LITE_MAX_OUTPUT_TOKENS`，**参数被截断不是写错 JSON**：拆小（长文档用
  `write` 的 `append=true`），别原样重试。

## 4 记忆

每目录一份 `mem.bin`+`mem.idx`；`/agent/knowledge/*` 长期事实、`/agent/session/<id>/*` 会话、
`/agent/working/*` 运行态（不注入 prompt）。**真要清空**：`rm mem.bin mem.idx` + 删对应
`~/.local/share/lite/sessions/<id>.jsonl`，否则下次启动会从备份捞回来。

- **自动注入是补料、不是查历史**：每轮首次请求注入一次（≤3 条/1200 字，查询 = 最近 user 文本前
  600 字），工具循环后续请求不再注入（保前缀缓存）。三道门在 `core/memory.lua:context`：空话结构判据
  （`继续`/`ok`/`嗯`）直接 0 条；top 分 < `LITE_RECALL_MIN_SCORE`(0.15) 整块丢；`LITE_RECALL_AUTO_KINDS`
  (默认 `fact,working,user`) **只放提炼层——`turn`/`epoch` 是「当时干了什么」的旧工作记录，不自动注入**。
  观测看 `lite state --json` 的 `recall` 字段（injected/dropped/skipped/scans）：`state` 是**另一个
  readonly 进程**，读不到运行中实例的内存，所以主进程每隔 `LITE_RECALL_STAT_SEC`(10s) 把计数器落盘到
  `/agent/working/recall_stat`；没收这份落盘，那些数恒为 0（别误读成「闸门没拦」）。TUI 状态栏
  `rc:I/D/S` 要 `LITE_TUI_RECALL_STAT=1` 才显示（每轮刷数字是噪声）。
- **召回是字面匹配、无向量**：`fact`(1.0) > `working`(0.9) > user 原文(0.8) > `epoch`(0.7) >
  `turn`(0.6)。换个说法可能一条不中，且它失败了你不知道。打分 = 覆盖率×饱和×年龄衰减×层级权重，
  **分不开相关与不相关**（实测噪声 0.345 vs 真命中 0.346）——别调阈值，要收窄查询词和 `kind`。
  auto 的 query = 最近 user 文本前 600 字（`prompt.recall_query`，短句会再拼上一条），所以
  「继续/回答我」拼出的 query 只能匹配到同类空话——要它有用，就在同一句里带上任务词。
- **查记忆 ≠ 读历史，两个工具别混用**：`recall` 是**关键词打分**（无时序、结果被截断）——回答
  「哪几条跟我这句话像」；`history` 是**按 msg 的 seq 原序读**（`limit`/`offset` 往前翻/`role`
  过滤）——回答「之前按什么顺序发生了什么」。要顺序用 `history`，要一句孤立事实用 `recall`。
  拿 `recall` 回顾进度，捞回来的是无时序碎片，还得自己重排（memory 那份 msg 带 `ts`，
  jsonl 与请求体不带，别把 `ts` 写回去）。
- **主动 `recall` 的边界**：只用在「窗口里确实没有、又非查不可」——hard_window 丢掉那段、用户说
  「上次/之前」、动手前核对旧结论。**查询词必须取自当前上下文**（用户原话里的名词、正在改的
  `file:symbol`、卡住的那条报错），它是**查询**不是话题：自拟一个别处的题目去查，捞回来的是全局
  旧账，还得再解释一遍「这跟当前问题无关」——那等于用一次无关召回污染后面几轮注入。**不许拿它
  当翻历史/回顾进度**：一轮翻 5 段旧 transcript 等于把已解决的问题重新塞回上下文，当前任务会被
  顶换。查回来先自问「这条服务当前哪句话」，答不上就别贴进回答。显式 recall 不走 auto 三道门
  （不判空话、无分地板、含 `turn`/`epoch`）；`msg/` 原文**默认不捞**，`transcript=true` 才顺带
  900 字/条、总 4000 字、≤5 条——真要原文/要顺序，用 `history`，别用 recall 的 transcript 兜。
- **`remember` 判据**：跨会话仍成立 + 重踩成本 > 记录成本。存坑，不存行号。
- **单写者**：抢不到 `mem.lock` 报「被 pid N 占着」并以**退出码 3** 拒绝启动；明知不落盘就 `--readonly`
  （`LITE_ALLOW_READONLY=1`，状态栏 `RO!`），只读实例不持 fd。
- **system prompt 必须字节稳定**：时钟/轮次/预算/工具**名字**都在消息末尾的 `runtime_block`，schema 以 API
  `tools` 为准；前缀 reset 按 `fold`/`hard_window`/`window` 记账。截断与环境变量见 README。

**外部 agent 接入（codex / Claude Code）**：`CLAUDE.md` 是指向本文件的软链，两边读同一份约定。

- 读：`lite --recall "<query>" [--shared] [--limit N] [--kind fact,turn]`——只读，不抢 `mem.lock`，
  lite 正跑着也能查本目录 `mem.bin`；`--shared` 再并上共享库 `memdb/`（其他 agent 写的）。
- 写：`lite --remember "<text>" [--key K] [--tags a,b]`——**只** append 共享库（`core/memdb.lua`，
  O_APPEND 单行、无需锁），所以外部进程随时可写；lite 自己的 `recall` 工具会把 memdb 并进结果
  （`core/tools.lua`），写得进来就读得到。不碰本地 `mem.bin` 是刻意的：那份要持锁。
- 批量搬：`--memory-export` / `--memory-import`（JSONL，本目录 `mem.bin`）；`--memdb-search` 查共享库。
- 一句话：**私有 `mem.bin` 归当前目录的 lite 实例，公共 `memdb/` 是所有 agent 的告示板**。

## 5 扩展

| 通道 | 谁写 | 纪律 |
|---|---|---|
| `helper/` | 模型自己，会话里临时起意 | 粗糙可接受，用完可删；按名即调，不承诺稳定 |
| `tools/` + `src/` | 人要长期用的 | 必须过 `tools/test.sh`、接口稳定、有文档 |

判据：「下个会话/下个用户也该有」→ 升级进 `tools/`+`src/`；只有当前任务有价值 → 留 `helper/` 用完即弃。
`tools/` 不是封地：不够用就改它、重编、测过、补文档，只是代价更高。

**选路（从省力到费劲，别跳级）**

1. **系统已有 `.so`** → `ffi.cdef` + `ffi.load`，一个 `helper/<x>.lua` 完事（零编译零子进程）。无头文件就
   `nm -D --defined-only lib<x>.so.N` 抄符号（范例 `helper/pdftext.lua`）；别猜符号表里没有的东西。
2. **库没有 / 热路径 / 复杂 ABI** → 自己写 C：`native build`（`helper/`）或 `src/<feature>/`（进仓库，
   封装到 `lua/ffi/<feature>.lua`，在 `lua/core/tools.lua` 暴露）。
3. **只跑一次** → `lua` 内联（进程外 30s 超时，崩了不带崩 agent），不落盘。

**改过 C/C++ 就必须重编 → 起验证实例跑真 prompt → 才 `/reboot`**（reboot 只重启进程、不编译；进程内
`ffi.load` 的同路径换不掉）：

1. 仓库 C/C++ → `./tools/build.sh`；**跑安装版就 `./tools/release.sh`**（`lua/` 是软链、`build/liblite_*.so`
   是 install 时的实体拷贝，只 build 会「新源码配旧二进制」；对不上就比两处 `.so` 大小）。
2. `helper/<x>.c` → `native action=build name=x`（每次出新 `<name>-<ts>.so`，免重启生效）。
3. 先进程外验：`./tools/lite-lua -e …` 或 `native action=run`，喂真实输入 + 空/非法/超限三边界。
4. **起一个验证实例走完真回合，过了才 reboot**：
   `./tools/run.sh serve --readonly --host 127.0.0.1 --port <备用>` —— 主进程占着 `mem.lock`，
   `--readonly` 才起得来；它跑的是**仓库树**（不是安装版），所以验的就是刚编的东西。
   然后 `curl -X POST …/prompt -d '{"prompt":"…"}'` 发一条**会走到新代码**的用例，判据看**返回文本**，
   **不能看 `/health`**：锁被占时它照样回 `live:true`，schema 还是旧的（`tools/serve_up.sh:197` 记着
   这种假成功——部署看着没问题、跑的还是旧二进制）。
5. `/reboot` 让新 `.so` 与 schema 进清单，再跑真实用例 + `./tools/test.sh`（ABI 改了忘改 cdef 在这炸）。

验证实例是只读的，**验不到落盘路径**（`mem.bin`/session/compact 的写只有 `test.sh` 覆盖）；动过这些照样
跑全量回归。别跳步：只改 C 不重编就 reboot、拿 `native build` 冒充 `./tools/build.sh`、改完 C 直接
`shutdown`。

**清单冻结，派发动态**：schema 启动扫一次并 memo（保前缀缓存），执行侧每次读盘（`loadfile` 重读、`.so` 按
`<name>.json` 重新 `ffi.load`）。所以改已存在插件的 `run`、`native build` 出新 `.so`、新建 `helper/x.lua`
都**立刻按名可调**（只是清单里没描述）；要进 API `tools` 清单才 `/reboot`；删插件立刻不可调用，残留的
schema 报 `helper not found`。原理见 `design.md:D5`，现有插件用 `lite plugins` 现查，**别背清单**。

**`/reboot`**：退出码 75 → 监督循环拉起新进程（裸跑退化成 `execv`），会话/记忆/todo 都在盘上，新进程自动
发「重启成功，继续工作。」；`/reboot <提示词>` 的提示词优先。`shutdown` 才是真停；serve/attach 不跑斜杠命令。

**native ABI**：`char *lite_helper(const char *input)` + 可选 `lite_helper_free`，UTF-8/JSON；
`scope=local|global` 决定写 `<cwd>/helper` 还是 `$LITE_ROOT/helper`。踩过的约束见 `design.md:D6`。

**hook 插件**：只返回 `hooks`（`before_tool`/`after_tool`/`on_user_turn`/`on_compact`/`on_session_end`）
不返回 `run` 的不进工具列表；`before_tool` 返回字符串即拦截（优先于审批），钩子错误 fail-open。插件与
agent 同进程同权限，跑不受信任的仓库用 `--no-plugins`/`LITE_PLUGINS=0`。

**结构**：共享逻辑放 `helper/lib/`（不是插件，不按名可调）；`helper/lib/app_<class>_map.lua` 是 `uimap`
生成的，**勿手改**。重活下沉 `src/`：`helper/<x>.lua` → `lua/ffi/<x>.lua` → `src/<x>/`。`lens` 只索引
cwd 之外的项目。

## 6 看见自己

先定位窗口再截图，别直接截全屏（会截到遮挡窗口）。

```bash
./tools/lite-lua tools/see.lua --list                        # 列可截窗口
./tools/lite-lua tools/see.lua --class wechat --width 1280   # 出图片路径，再 read
./tools/run.sh --tui --snapshot out.txt                      # 文本快照验收 TUI
./tools/run.sh state --json                                  # 进程/锁/用量
```

**自造 GUI 的验收环**：编译 → 起进程 → `see.lua --pid $PID`（重名别靠 `--name`）→ `read` 图 →
`Xdo:click(win,x,y,btn)`（窗口内坐标）→ 再截再断言。断言优先截图 diff；OCR 认不了窄数字，要认就零填充
`%02d`。`--width` 只缩不放。

## 7 serve

`./tools/run.sh serve --host 0.0.0.0 --port 8765`：同一端口靠首包嗅探分流 JSONL(attach)/HTTP，HTTP 复用同
一条队列和同一个 agent（谁先来谁先答）；**不鉴权**，暴露面由 `--host` 控（默认 `127.0.0.1`）。
`GET /health` 探活不排队；`POST /prompt` 收 `{"prompt":"…"}`（也收裸文本）回 `{"ok":true,"text":…}`，
超时（`LITE_SERVE_HTTP_TIMEOUT`，900s）回 504。

盒子/长期在线用 `./tools/serve_up.sh start|stop|status|logs`（默认 `0.0.0.0:8765`，workdir
`$HOME/.local/share/lite-serve`，setsid 自监督 → `reboot` 的 exit 75 与崩溃都自愈）。**要开机自启**
（盒子断电后没人 ssh 进去拉）用 `sudo ./tools/serve_service.sh install`：system 级 unit 跑
`serve_up.sh --loop`，内层管 75/崩溃退避、外层 systemd 只管内层死掉；接管后停用 `systemctl stop`。

判「远端闲置没」用 `lite serve --probe HOST:PORT`（采样 3 次、间隔 2s）：**单次采样不当判决**
（`active_proc:alive()` 是「尽快」不是瞬时）。退出码 0=`wake`、3=`busy`、4=`unreachable`、
5=`unstable`（再采）。设计见 `design.md:D8`。

## 8 进化

**进化任务由人下达**：lite 没有内在目标，是「接到任务就能把能力补齐的执行器」，不是「自己找活干」。
环 = 感知（内置工具 / 系统 `.so` / `helper/` 有没有：`lite plugins`、`ldconfig -p`、`nm -D`）→ 造（§5
选路）→ 验（真实输入 + 空/非法/超限，进程外）→ 留（一次性 `helper/`，长期 `tools/`+测试+本文件）。

**靠摩擦小，不靠聪明**：造/试/退（`git checkout`+重编+reboot）/留 都便宜，不必事前判准——
`tools/test.sh` 只测契约；`helper/*.so` 多版本共存无害（按 `<name>.json` 取）。

**知识来源与冲突**：代码 > gitlog > 本文件 > `mem.bin`。冲突时**代码赢**，顺手修注解。跨实例知识放
gitlog（`git pull` 即合并）；`mem.bin` 不进 git，它是缓存不是真相。commit subject 做目录、body 记「为什么」
和「反着改会踩什么」；踩过一次写 body，两次升级进本文件。

**多实例收敛**：一致 = 源码一致 + 重编 + `reboot`。C/ABI 硬验证放远程实例（`design.md:D10`），本机只做
小改与文本级验证；slave 验过才 commit，master 只 `git pull`+重编+reboot。参考项目见 `design.md` 附录 A。
