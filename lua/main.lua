-- lite 入口：--check / --once / --recall；支持 --json 供 agent 驱动。
local VERSION = "0.1.1"

local function shq(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function usage()
    io.write([[
lite — DeepSeek 终端 coding agent

用法:
  lite                         交互式终端 UI（默认，等价于 --tui）
  lite --tui                   同上，显式写法
  lite serve --port 8765       启动 headless 服务端（TCP JSONL + 两个 HTTP 端点）
                               GET  /health              探活（免鉴权）
                               POST /prompt {"prompt":"..."}  直接下指令给 lite 执行
  lite serve --host 0.0.0.0    给局域网里的应用当大脑（不做鉴权，靠 host 控制暴露面）
  lite serve --port 8765 --wake 300 --task "检查 CI"   定时唤醒
  lite serve --probe HOST:PORT [--samples 3] [--interval 2]
                               去抖探活（master 用）：连续 N 次「活着且空闲」才返回 0，
                               3=还在干活 4=连不上 5=采样不稳，不需要 API key
  lite attach --port 8765      连接服务端并显示 TUI
  lite attach --port 8765 --tmux  在新 tmux 窗口 attach
  lite setup [--port 8080]     起初始化网页：浏览器填 DeepSeek API Key → 写
                               ~/.config/lite/.env(0600)。不需要已有 key，默认绑 0.0.0.0
                               （--host/--env-file/--no-verify/--base-url 可选）
  lite --tui --snapshot out.txt   输出整屏快照（AI 验收）
  lite --reboot                重启后自动继续：起来就把上一轮 /reboot 留下的提示词发出去
                               （没留就用默认的「重启成功，继续工作。」）
  lite --wx                    微信模式起手：常驻轮询「文件传输助手」，手机发的
                               「lite 指令」当任务跑，回执发回微信（= #微信模式）
  lite state [--json]          输出会话/记忆/todo 状态
  lite sessions [--json]       列出同 cwd 会话
  lite plugins [--json]        列出 helper/ 插件与加载错误
  lite --check                 检查运行依赖
  lite --once "<prompt>"       无 UI 单轮/工具循环（流式输出）
  lite --recall "<query>" [--shared] [--limit N] [--kind fact,turn]
                               查询当前目录的本地记忆（--shared 连共享库 memdb/ 一起看）
  lite --remember "<text>" [--key K] [--tags a,b]
                               往共享库写一条记忆：不加锁、lite 跑着也能写，
                               是 codex / Claude Code 等外部 agent 的写入口
  lite --memory-export [f.jsonl] [--prefix P]... [--all]
                               把知识层记忆导出成 JSONL（省略文件则打到 stdout）
  lite --memory-import f.jsonl [--dry-run]
                               从 JSONL 导入/合并记忆（同 key 覆盖，逐行容错）
  lite --memdb [--json]        共享记忆库：目录、总条数、每个 agent 写了多少
  lite --memdb-search "<query>"
                               搜共享库（其他 agent 的记忆也在里面；空 query = 最近写的）
                               LITE_MEMDB_DIR 指到共享盘即多机共享，LITE_AGENT_NAME 改自己的署名
  lite --version               版本
  lite --help                  帮助

选项:
  --json                       机器可读 JSONL 输出（AI agent 友好）
  --thinking                   启用 DeepSeek thinking（reasoning_content）
  --reasoning-effort LEVEL     high | medium | low
  --sandbox                    bash 使用 bwrap 沙箱（需安装 bubblewrap）
  --approval auto|ask|deny     工具审批策略（默认 auto）
  --no-plugins                 禁用 helper/ 插件与 hook（默认启用）
  --reboot                     重启后自动继续（见用法里那条）
  --wx                         起手就把微信模式拉起来（= 在输入框敲 #微信模式）
  --wx-interval N              微信轮询间隔秒（默认 10）
  --max-turns N                单次任务工具循环上限（默认 256）
  --readonly                   明知不落盘也照跑（mem.lock 被占时不拒绝启动）
  --debug                      开启调试日志（默认 $TMPDIR/lite-debug.jsonl）
  --debug-log PATH             写 JSONL 调试日志（provider/HTTP）

环境:
  DEEPSEEK_API_KEY             必需
  DEEPSEEK_BASE_URL            默认 https://api.deepseek.com
  DEEPSEEK_MODEL               默认 deepseek-flash
  LITE_CWD                     默认当前目录
  LITE_MAX_TURNS               默认 256
  LITE_JSON=1                  等价于 --json
  LITE_ALLOW_READONLY=1        等价于 --readonly

状态: 无参数启动即交互入口（与 --tui 等价）；--once 用于脚本/CI。
]])
end

local args = {}
for i = 1, #arg do args[#args + 1] = arg[i] end

local json = os.getenv("LITE_JSON") == "1"
local clean = {}
for i = 1, #args do
    if args[i] == "--json" then
        json = true
    else
        clean[#clean + 1] = args[i]
    end
end

-- LITE_TRACE_PERFMAP=1：把本进程的 JIT trace 写成 /tmp/perf-<pid>.map 并持续刷新。
-- 只有这张表能让 perf / lua/trace/engine.lua 把匿名可执行页（JIT 机器码）叫成
-- `file.lua:行 [trN]`——否则火焰图上只有 0x7f.. 和 [unknown]。启动期就开，
-- 连加载阶段编译出来的 trace 也带源码行。实现与开销见 lua/trace/jitmap.lua。
if os.getenv("LITE_TRACE_PERFMAP") == "1" then
    local ok, jm = pcall(require, "trace.jitmap")
    if ok and jm then pcall(jm.start, { quiet = true }) end
end

local function emit(obj)
    local cjson = require("cjson")
    io.write(cjson.encode(obj), "\n")
    io.flush()
end

-- 子命令识别：`lite` 不带参数就是交互 TUI；`lite --snapshot out.txt` 这种只给
-- TUI 选项、没写子命令的写法也当 TUI 处理（选项原样转发）。`--help/-h` 仍打用法。
local SUBCOMMANDS = {
    ["--version"] = true, ["--help"] = true, ["-h"] = true,
    serve = true, ["--serve"] = true, attach = true, ["--attach"] = true,
    setup = true, ["--setup"] = true,
    state = true, ["--state"] = true, sessions = true, ["--sessions"] = true,
    plugins = true, ["--plugins"] = true,
    ["--check"] = true, ["--recall"] = true, ["--remember"] = true,
    ["--tui"] = true, ["--once"] = true,
    ["--memory-export"] = true, ["--memory-import"] = true,
    ["--memdb"] = true, ["--memdb-search"] = true,
    ["--gui"] = true,
}

-- 子命令不必是首个参数：`lite --readonly --once "..."` 里 `--readonly` 不是子命令，
-- 但后面还有个真的。旧逻辑只看 clean[1]，于是 --once 退化成 TUI 的「多余参数」
-- 被静默忽略（实测：本该跑单轮，结果开了交互界面，task 白跑）。现在整串扫一遍找
-- 第一个子命令，把其余参数按原序留给它。
-- 取值选项的名字要先登记，否则 `lite --snapshot serve` 会把 serve 当子命令。
local VALUE_FLAGS = {
    ["--port"] = true, ["--host"] = true, ["--probe"] = true, ["--samples"] = true,
    ["--interval"] = true, ["--probe-timeout"] = true, ["--http-timeout"] = true,
    ["--wake"] = true, ["--wake-max"] = true, ["--task"] = true, ["--task-file"] = true,
    ["--snapshot"] = true, ["--snapshot-text"] = true, ["--width"] = true,
    ["--env-file"] = true, ["--base-url"] = true, ["--max-seconds"] = true,
    ["--height"] = true, ["--session"] = true, ["--reasoning-effort"] = true,
    ["--approval"] = true, ["--max-turns"] = true, ["--debug-log"] = true,
    ["--prefix"] = true, ["--wx-interval"] = true,
}

local cmd, cmd_at, rest = nil, nil, {}
do
    local i = 1
    while i <= #clean do
        if SUBCOMMANDS[clean[i]] then cmd, cmd_at = clean[i], i break end
        if VALUE_FLAGS[clean[i]] then i = i + 1 end
        i = i + 1
    end
end
if cmd == nil then
    -- 没有子命令：首参是非选项就照旧当未知子命令报错（别降级成 TUI 的普通参数），
    -- 否则（空/纯选项）就是交互 TUI，选项原样转发。
    if clean[1] and clean[1]:sub(1, 1) ~= "-" then
        cmd, cmd_at = clean[1], 1
    else
        cmd = "--tui"
    end
end
for i = 1, #clean do
    if i ~= cmd_at then rest[#rest + 1] = clean[i] end
end

local function default_debug_log()
    return (os.getenv("TMPDIR") or "/tmp") .. "/lite-debug.jsonl"
end

local function parse_flags(list)
    local flags, pos = {}, {}
    local i = 1
    while i <= #list do
        local a = list[i]
        if a == "--port" then
            flags.port = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--host" then
            flags.host = list[i + 1]
            i = i + 2
        elseif a == "--probe" then
            flags.probe = list[i + 1]
            i = i + 2
        elseif a == "--samples" then
            flags.samples = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--interval" then
            flags.interval = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--probe-timeout" then
            flags.probe_timeout = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--http-timeout" then
            flags.http_timeout = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--no-verify" then
            -- setup：离线/内网盒子也能先把 key 存下来（跳过打 API 验活）
            flags.no_verify = true
            i = i + 1
        elseif a == "--env-file" then
            flags.env_file = list[i + 1]
            i = i + 2
        elseif a == "--base-url" then
            flags.base_url = list[i + 1]
            i = i + 2
        elseif a == "--max-seconds" then
            flags.max_seconds = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--tmux" then
            flags.tmux = true
            i = i + 1
        elseif a == "--wake" then
            flags.wake = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--wake-max" then
            flags.wake_max = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--task" then
            flags.task = list[i + 1]
            i = i + 2
        elseif a == "--task-file" then
            flags.task_file = list[i + 1]
            i = i + 2
        elseif a == "--snapshot" then
            flags.snapshot = list[i + 1]
            i = i + 2
        elseif a == "--snapshot-text" then
            flags.snapshot_text = list[i + 1]
            i = i + 2
        elseif a == "--snapshot-todo" then
            flags.snapshot_todo = true
            i = i + 1
        elseif a == "--snapshot-diff" then
            flags.snapshot_diff = true
            i = i + 1
        elseif a == "--width" then
            flags.width = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--height" then
            flags.height = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--session" then
            flags.session = list[i + 1]
            i = i + 2
        elseif a == "--thinking" then
            flags.thinking = true
            i = i + 1
        elseif a == "--reasoning-effort" then
            flags.reasoning_effort = list[i + 1]
            i = i + 2
        elseif a == "--reboot" then
            flags.reboot = true
            i = i + 1
        elseif a == "--wx" then
            flags.wx = true
            i = i + 1
        elseif a == "--wx-interval" then
            flags.wx_interval = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--no-plugins" then
            flags.no_plugins = true
            i = i + 1
        elseif a == "--sandbox" then
            flags.sandbox = true
            i = i + 1
        elseif a == "--approval" then
            flags.approval = list[i + 1]
            i = i + 2
        elseif a == "--max-turns" then
            flags.max_turns = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--debug" then
            flags.debug = true
            i = i + 1
        elseif a == "--debug-log" then
            flags.debug_log = list[i + 1]
            i = i + 2
        elseif a == "--readonly" then
            -- 显式认领"本次不落盘"：抢不到 mem.lock 时不再拒绝启动。
            flags.readonly = true
            i = i + 1
        elseif a == "--key" then
            -- --remember 的记忆键；缺值当场报错（别让 key 变空走到 append 里报 empty key）
            local v = list[i + 1]
            if not v then
                io.stderr:write("lite: --key needs a value\n")
                os.exit(2)
            end
            flags.key = v
            i = i + 2
        elseif a == "--tags" then
            local v = list[i + 1]
            if not v then
                io.stderr:write("lite: --tags needs a value\n")
                os.exit(2)
            end
            flags.tag_list = {}
            for t in tostring(v):gmatch("[^,]+") do
                t = t:gsub("^%s+", ""):gsub("%s+$", "")
                if t ~= "" then flags.tag_list[#flags.tag_list + 1] = t end
            end
            i = i + 2
        elseif a == "--shared" then
            -- --recall/--remember 是否带上共享库（memdb/，其他 agent 写的）
            flags.shared = true
            i = i + 1
        elseif a == "--limit" then
            flags.limit = tonumber(list[i + 1])
            i = i + 2
        elseif a == "--kind" then
            flags.kind = list[i + 1]
            i = i + 2
        elseif a == "--prefix" then
            -- 可重复（--memory-export 一次挑几个前缀）；缺值当场报错，
            -- 别让 nil 一路传到 export 里变成"筛掉一切"的空结果。
            local v = list[i + 1]
            if not v then
                io.stderr:write("lite: --prefix needs a value\n")
                os.exit(2)
            end
            flags.prefix = flags.prefix or {}
            flags.prefix[#flags.prefix + 1] = v
            i = i + 2
        elseif a == "--all" then
            flags.all = true
            i = i + 1
        elseif a == "--dry-run" then
            flags.dry_run = true
            i = i + 1
        else
            pos[#pos + 1] = a
            i = i + 1
        end
    end
    return flags, pos
end

-- 抢不到 mem.lock 的写实例：从「静默降级」改成「当场拒绝」。
-- 旧行为是 stderr 打一行就照跑，于是整段对话 / remember / todo 全落进虚空，
-- 直到下次启动才发现历史少了一截（实测踩过）。要么先把占锁的进程关掉，
-- 要么显式 --readonly / LITE_ALLOW_READONLY=1 承认"这次不落盘"。
local function allow_readonly(flags)
    if flags and flags.readonly then return true end
    local env = os.getenv("LITE_ALLOW_READONLY")
    return env == "1" or env == "true" or env == "yes"
end

local function memory_busy_error(memory)
    local st = memory:status()
    local who = "another lite process"
    local lk = st.lock
    if lk and lk.pid then
        who = string.format("pid %d", lk.pid)
        if lk.comm and lk.comm ~= "" then who = who .. " (" .. lk.comm .. ")" end
    end
    return string.format(
        "lite: memory is locked by %s in %s\n" ..
        "  refusing to run without write access: turns/remember/todo would be silently dropped.\n" ..
        "  close that instance, or pass --readonly (LITE_ALLOW_READONLY=1) to run anyway.\n",
        who, tostring(st.dir))
end

-- 自重启的兜底路径：execv 原地换进程（进程还是同一个，只换镜像）。
-- 正常走的是 main.lua 末尾那条「退出码 75 → tools/lite-lua 监督循环拉起新进程」，
-- 只有裸跑（`luajit lua/main.lua`、不经 wrapper 的安装部署）才落到这里。终端、
-- 工作目录、会话 id 全部保留，只有代码/插件清单重新加载（`native build` 出的
-- 新 .so、新建的 helper/*.lua 都能上桌）。
--
-- argv 直接从 `arg` 表还原：`arg[-1]` 是最靠近脚本的那一项，`arg[-2..]` 往前是
-- 它的选项（外层包装脚本 tools/lite-lua 会塞 `-e <prelude>`），`arg[0]` 是脚本，
-- `arg[1..]` 是 lite 自己的参数。所以无论从 run.sh / lite-lua / 裸 luajit 启动
-- 都能原样重启。重启链不设上限（见 tools/lite-lua 里的说明）。
local function exec_self(extra)
    local ffi = require("ffi")
    pcall(ffi.cdef, [[
        int execv(const char *path, char *const argv[]);
    ]])
    local path = arg[-1]
    if not path then return false, "cannot locate interpreter (arg[-1])" end

    local keep, argv = {}, {}
    local function push(s)
        local c = ffi.cast("char *", tostring(s))
        keep[#keep + 1] = c
        argv[#argv + 1] = c
    end
    -- 解释器调用前缀：arg[-1] 是最靠近脚本的那一项（多 -e 时是最后一个 chunk），
    -- 往前依次是它的选项、最右端才是解释器本体 —— 倒序抄回去正好是命令行原序。
    local prefix, i = {}, -1
    while arg[i] do prefix[#prefix + 1] = arg[i]; i = i - 1 end
    for j = #prefix, 1, -1 do push(prefix[j]) end
    push(arg[0] or "lua/main.lua")
    local seen = false
    for j = 1, #arg do
        push(arg[j])
        if arg[j] == "--reboot" then seen = true end
    end
    -- 新进程带 --reboot 起来 → 输入框自动填「重启成功，继续工作。」再提交。
    if not seen then push("--reboot") end

    local arr = ffi.new("char *[?]", #argv + 1)
    for j = 1, #argv do arr[j - 1] = argv[j] end
    io.stdout:flush()
    io.stderr:flush()
    ffi.C.execv(prefix[#prefix] or path, arr)
    return false, "execv failed: " .. tostring(ffi.errno())
end

if cmd == "--version" then
    if json then emit({ type = "version", version = VERSION })
    else print("lite " .. VERSION) end
    os.exit(0)
elseif cmd == "--help" or cmd == "-h" then
    usage()
    os.exit(0)
elseif cmd == "setup" or cmd == "--setup" then
    -- 初始化页：盒子/新机器没有 API key 时，起一个网页让人填，填完写进 .env。
    -- 不需要 API key、不需要 mem.lock、不加载插件——它比 agent 本身还早一层。
    local flags = parse_flags(rest)
    local setup = require("core.setup")
    local host = flags.host or setup.DEFAULT_HOST
    local port = flags.port or tonumber(os.getenv("LITE_SETUP_PORT")) or setup.DEFAULT_PORT
    local env_path = flags.env_file or setup.env_path()
    local ok, err = setup.run({
        host = host,
        port = port,
        env_path = env_path,
        hostname = setup.hostname(),
        verify = not flags.no_verify,
        base_url = flags.base_url,
        max_seconds = flags.max_seconds,
        on_ready = function(srv)
            -- 绑 0.0.0.0 时不能把通配地址印给人：现取本机 IP 拼 URL（core/netif.lua）。
            local shown = require("core.netif").url(srv.port, host)
            io.write(string.format(
                "lite setup: 用浏览器打开 %s/index.html 填 DeepSeek API Key\n" ..
                "  写入 %s（0600），Ctrl+C 停。\n", shown, env_path))
            io.flush()
        end,
        on_request = function(req, n)
            if flags.debug then
                io.write(string.format("lite setup: #%d %s %s\n", n,
                    tostring(req and req.method), tostring(req and req.path)))
            end
        end,
    })
    if not ok then
        io.stderr:write("lite setup: " .. tostring(err) .. "\n")
        os.exit(1)
    end
    os.exit(0)
elseif cmd == "serve" or cmd == "--serve" then
    local flags = parse_flags(rest)
    -- `--probe HOST:PORT`：master 侧的去抖探活，不启动服务端、不需要 API key，
    -- 只采 N 次 /health 然后按退出码给结论（见 core/serve_watch.lua 的码表）。
    if flags.probe then
        local spec = tostring(flags.probe)
        local phost, pport = spec:match("^(.-):(%d+)$")
        if not phost then phost, pport = "127.0.0.1", spec:match("^(%d+)$") end
        if not pport then
            io.stderr:write("lite serve --probe: expected HOST:PORT or PORT\n")
            os.exit(2)
        end
        local w = require("core.serve_watch").run(phost, pport, {
            samples = flags.samples,
            interval = flags.interval,
            timeout = flags.probe_timeout,
        })
        if json then
            emit({ type = "probe", host = phost, port = tonumber(pport),
                   decision = w.decision, reason = w.reason,
                   idle = w.idle, busy = w.busy, down = w.down,
                   samples = w.samples, trace = w.trace })
        else
            print(string.format("%s %s:%s — %s (%d idle / %d busy / %d down of %d)",
                w.decision, phost, pport, w.reason, w.idle, w.busy, w.down, w.samples))
        end
        os.exit(w:exit_code())
    end
    local config = require("core.config").load()
    if flags.thinking then config.thinking = true end
    if flags.reasoning_effort then config.reasoning_effort = flags.reasoning_effort end
    if flags.sandbox then config.sandbox = "enforce" end
    if flags.approval then config.approval = flags.approval end
    if flags.no_plugins then config.plugins = false end
    if flags.max_turns then config.max_turns = flags.max_turns end
    if flags.debug_log then config.debug_log = flags.debug_log end
    if flags.debug and not config.debug_log then config.debug_log = default_debug_log() end
    if not config.api_key or config.api_key == "" then
        io.stderr:write("lite: missing DEEPSEEK_API_KEY\n")
        os.exit(2)
    end
    local port = flags.port or tonumber(os.getenv("LITE_SERVE_PORT")) or 8765
    -- `/reboot <prompt>` 或 reboot 工具带 prompt 留下的那句话：新进程带 --reboot
    -- 起来时一次性取走，起来后作为第一条消息提交（serve 没有输入框，只能排队）。
    local resume_text
    if flags.reboot then resume_text = require("core.reboot").take(config.cwd) end
    local ok, err, stop = require("core.serve").run({
        host = flags.host,
        port = port,
        http_timeout = flags.http_timeout,
        config = config,
        wake = flags.wake,
        max_runs = flags.wake_max,
        task = flags.task,
        task_file = flags.task_file,
        resume_text = resume_text,
        allow_readonly = allow_readonly(flags),
    })
    if not ok then
        io.stderr:write("lite serve: " .. tostring(err) .. "\n")
        os.exit(1)
    end
    -- reboot 工具在 serve 里同样是「换一个全新进程」：先把提示词落盘（只有文件能
    -- 跨过进程边界），再走和 TUI 同一条路——受监督时 exit 75 让 wrapper 拉起，
    -- 裸跑时 execv 原地换镜像（新进程带 --reboot 取回那句话）。
    if stop and stop.mode == "reboot" then
        require("core.reboot").save(stop.prompt, config.cwd)
        io.stdout:flush()
        io.stderr:flush()
        if os.getenv("LITE_SUPERVISED") == "1" then os.exit(75) end
        local rok, rerr = exec_self()
        if not rok then
            io.stderr:write("lite serve: reboot failed: " .. tostring(rerr) .. "\n")
            os.exit(1)
        end
    end
    os.exit(0)
elseif cmd == "attach" or cmd == "--attach" then
    local flags = parse_flags(rest)
    local host = flags.host or "127.0.0.1"
    local port = flags.port or tonumber(os.getenv("LITE_SERVE_PORT")) or 8765
    if flags.tmux then
        local root = os.getenv("LITE_ROOT") or "."
        local cmdline = string.format(
            "tmux new-window -n lite-attach '%s/tools/lite attach --port %d --host %s'",
            root, port, host)
        local rc = os.execute(cmdline)
        os.exit(rc and 0 or 1)
    end
    local ok, err = require("tui.attach").run({ host = host, port = port })
    if not ok then
        io.stderr:write("lite attach: " .. tostring(err) .. "\n")
        os.exit(1)
    end
    os.exit(0)
elseif cmd == "state" or cmd == "--state" or cmd == "sessions" or cmd == "--sessions" then
    local flags = parse_flags(rest)
    local config = require("core.config").load()
    local Memory = require("core.memory")
    local memory, merr = Memory.new({
        dir = config.memory_dir or config.cwd,
        max_mb = config.memory_mb,
        flush_sec = config.memory_flush,
        readonly = true,
    })
    if not memory then
        io.stderr:write("lite: " .. tostring(merr) .. "\n")
        os.exit(2)
    end

    local sessions = memory:list_sessions(config.cwd, 20)
    local sid = flags.session or (sessions[1] and sessions[1].id)
    local saved = sid and memory:get("/agent/session", sid .. "/todos") or nil
    local todos = type(saved) == "table" and (saved.items or saved) or {}
    local is_sessions = (cmd == "sessions" or cmd == "--sessions")

    local out = {
        type = is_sessions and "sessions" or "state",
        cwd = config.cwd,
        model = config.model,
        sessions = sessions,
    }
    if not is_sessions then
        out.session = sid
        out.todos = todos
        out.memory = memory:stats()
        -- 是不是真的能落盘：只看 mem.bin 有数据是不够的，还要知道有没有别的
        -- 实例正占着 mem.lock（那意味着本进程的写全被丢掉）。
        out.memory_lock = memory:status()
        out.wake = memory:get("/agent/working", "wake")
        -- 召回闸门口径：injected/dropped/skipped 三者的比例是「自动注入该不该收窄」
        -- 唯一的证据。本进程是 readonly 的另一个进程，读不到运行中实例的内存，
        -- 所以看主进程落在 /agent/working/recall_stat 的那份（带 pid/ts）。
        out.recall = memory:get("/agent/working", "recall_stat")
        -- 缓存账本：命中率抖动要能归因。fold（摘要压缩）与 hard_window（丢弃兜底）
        -- / window（/compact N 手动滑窗）成因完全不同，分开摆出来才看得出该调哪个。
        local usage = sid and memory:load_usage(sid) or nil
        if type(usage) == "table" then
            local hit, miss = tonumber(usage.cache_hit) or 0, tonumber(usage.cache_miss) or 0
            out.usage = {
                requests = tonumber(usage.requests) or 0,
                prompt = tonumber(usage.prompt) or 0,
                completion = tonumber(usage.completion) or 0,
                cache_hit = hit,
                cache_miss = miss,
                cache_ratio = (hit + miss) > 0 and (hit / (hit + miss)) or nil,
                prefix_ratio = (tonumber(usage.prefix_denom) or 0) > 0
                    and ((tonumber(usage.prefix_hit) or 0) / usage.prefix_denom) or nil,
                usage_unknown = tonumber(usage.usage_unknown) or 0,
                resets = {
                    fold = tonumber(usage.reset_fold) or 0,
                    hard_window = tonumber(usage.reset_hard) or 0,
                    window = tonumber(usage.reset_window) or 0,
                    other = tonumber(usage.reset_other) or 0,
                    -- 位移账：trim 的真实代价量级（丢了多少字符 / 平均每次丢多少）。
                    -- 判前缀健康看 miss 与它的比值，别只看 reset 次数。
                    trim_events = tonumber(usage.trim_events) or 0,
                    dropped_chars = tonumber(usage.dropped_chars) or 0,
                },
                last_reset = usage.last_reset,
            }
        end
    end

    if json then
        emit(out)
    else
        print("cwd   " .. config.cwd)
        print("model " .. config.model)
        for _, s in ipairs(sessions) do
            print(string.format("%s  turns=%s  %s", s.id,
                tostring(s.turns or 0), tostring(s.title or "")))
        end
        if not is_sessions then
            local st = out.memory or {}
            print(string.format("memory count=%d used=%d max=%d",
                st.count or 0, st.used or 0, st.max or 0))
            local lk = out.memory_lock or {}
            if lk.free == false then
                print("memory lock  busy: " .. require("core.memory").lock_message(lk.dir, lk.lock))
            elseif lk.free == true then
                print("memory lock  free (no writable instance holds it)")
            else
                print("memory lock  unknown")
            end
            local rc = out.recall
            if type(rc) == "table" then
                -- injected/dropped/skipped 的比值就是「自动注入该不该收窄」的证据：
                -- skipped 高 = 空话/低分闸门在拦；dropped 高 = 候选里一堆噪声。
                print(string.format(
                    "recall calls=%d injected=%d dropped=%d skipped=%d  pid=%s  %s",
                    tonumber(rc.calls) or 0, tonumber(rc.injected) or 0,
                    tonumber(rc.dropped) or 0, tonumber(rc.skipped) or 0,
                    tostring(rc.pid or "-"),
                    rc.ts and os.date("%Y-%m-%d %H:%M:%S", rc.ts) or "-"))
            end
            local u = out.usage
            if u then
                print(string.format(
                    "usage req=%d cache=%s prefix=%s unknown=%d  resets fold=%d hard_window=%d window=%d",
                    u.requests,
                    u.cache_ratio and string.format("%.0f%%", u.cache_ratio * 100) or "-",
                    u.prefix_ratio and string.format("%.0f%%", u.prefix_ratio * 100) or "-",
                    u.usage_unknown,
                    u.resets.fold, u.resets.hard_window, u.resets.window))
                if u.last_reset then
                    print(string.format("last cache reset  %s  dropped=%d  %s",
                        tostring(u.last_reset.kind or "?"),
                        tonumber(u.last_reset.dropped) or 0,
                        u.last_reset.ts and os.date("%Y-%m-%d %H:%M:%S", u.last_reset.ts) or "-"))
                end
            end
            for _, t in ipairs(todos) do
                print(string.format("[%s] %s", tostring(t.status), tostring(t.content)))
            end
        end
    end
    memory:close()
    os.exit(0)
elseif cmd == "plugins" or cmd == "--plugins" then
    -- helper/ 是隐式加载的：坏了、被 --no-plugins 关掉、藏在哪个 root，都只能问这里。
    local flags = parse_flags(rest)
    local config = require("core.config").load()
    if flags.no_plugins then config.plugins = false end
    local Tools = require("core.tools")
    local tools = Tools.new({ cwd = config.cwd, plugins = config.plugins })
    local rep = tools:plugin_report()
    if json then
        emit({ type = "plugins", cwd = config.cwd, plugins = rep })
    else
        print("cwd " .. config.cwd)
        print(tools:plugins_report())
    end
    os.exit(0)
elseif cmd == "--check" then
    local deps = require("core.deps")
    local ok, rows = deps.check()
    if json then
        emit({ type = "check", ok = ok, deps = rows })
    else
        for _, r in ipairs(rows) do
            print(string.format("[%s] %-8s %s", r.ok and "OK" or "FAIL", r.name, r.detail))
        end
    end
    os.exit(ok and 0 or 1)
elseif cmd == "--recall" then
    -- 走 parse_flags 的 pos，别再拿 rest[1]：`lite --readonly --recall x` 时
    -- rest[1] 是 --readonly，会把选项名当查询词（查空还要以为记忆没了）。
    local flags, pos = parse_flags(rest)
    local query = table.concat(pos, " ")
    local config = require("core.config").load()
    local Memory = require("core.memory")
    local memory, merr = Memory.new({
        dir = config.memory_dir or config.cwd,
        max_mb = config.memory_mb,
        flush_sec = config.memory_flush,
        readonly = true,
    })
    if not memory then
        if json then emit({ type = "error", error = tostring(merr) })
        else io.stderr:write("lite: " .. tostring(merr) .. "\n") end
        os.exit(2)
    end
    local limit = flags.limit or 10
    local items = memory:recall(query, limit, { kind = flags.kind })
    -- --shared：连共享库（memdb/，其他 agent 和新进程写的）一起看。
    -- 本地条目在前、共享条目在后——本机亲眼所见，可信度天然更高；
    -- 同一段文本两边都有时只留本地那条，别占两行。
    local shared_n = 0
    if flags.shared then
        local Memdb = require("core.memdb")
        local seen = {}
        for _, it in ipairs(items) do
            seen[(it.text or ""):gsub("%s+", " "):lower()] = true
        end
        local hits = Memdb.search(query, limit)
        for _, r in ipairs(hits) do
            local norm = (r.text or ""):gsub("%s+", " "):lower()
            if not seen[norm] then
                seen[norm] = true
                shared_n = shared_n + 1
                items[#items + 1] = {
                    key = "shared@" .. tostring(r.origin or "?"),
                    text = string.format("%s: %s", tostring(r.key), tostring(r.text)),
                    score = r.score, shared = true,
                }
            end
        end
    end
    if json then
        emit({ type = "memory", dir = memory.dir, items = items, shared = shared_n })
    elseif #items == 0 then
        print("no memory in " .. memory.dir)
    else
        for _, it in ipairs(items) do
            print(string.format("[%.2f] %s\n  %s", it.score or 0, it.key, it.text or ""))
        end
    end
    memory:close()
    os.exit(0)
elseif cmd == "--remember" then
    -- 外部 agent（codex / Claude Code / 脚本）的写入口。
    -- 只写共享库 memdb/：O_APPEND 单行，不需要 mem.lock，lite 正跑着也能写。
    -- 不碰本地 mem.bin 是刻意的——那份要持锁，外人在别人的会话里抢锁会把主进程挤成只读。
    -- lite 自己的 recall 工具会把 memdb 并进结果（core/tools.lua），所以写得进来就读得到。
    local flags, pos = parse_flags(rest)
    local text = table.concat(pos, " ")
    if text:gsub("%s+", "") == "" then
        if json then emit({ type = "error", error = "--remember needs text" })
        else io.stderr:write("lite: --remember \"<text>\" [--key K] [--tags a,b]\n") end
        os.exit(2)
    end
    local key = flags.key
    if not key or key == "" then
        -- 没给 key 就用正文打头当键：共享库的 key 只是标签，检索靠 text 打分。
        local brief = text:gsub("%s+", " ")
        if #brief > 40 then brief = brief:sub(1, 40) end
        key = "/agent/knowledge/" .. brief
    end
    local Memdb = require("core.memdb")
    local cwd = require("core.config").load().cwd
    local ok, res = Memdb.append({
        key = key, text = text, tags = flags.tag_list,
        cwd = cwd,
    })
    if not ok then
        if json then emit({ type = "error", error = tostring(res) })
        else io.stderr:write("lite: remember failed: " .. tostring(res) .. "\n") end
        os.exit(1)
    end
    if json then
        emit({ type = "remember", key = key, file = res, origin = Memdb.origin() })
    else
        print(string.format("remembered %s → %s", key, tostring(res)))
    end
    os.exit(0)
elseif cmd == "--memdb" or cmd == "--memdb-search" then
    -- 共享记忆库只有一个操作模型：谁都能 append，谁都能扫全库自己筛。
    -- 所以 CLI 也只给两个动作——看有什么、搜一下。
    local Memdb = require("core.memdb")
    if cmd == "--memdb-search" then
        -- 同 --recall：只把 pos 当查询词，选项留在 flags 里
        local _, pos = parse_flags(rest)
        local query = table.concat(pos, " ")
        local hits, scanned = Memdb.search(query, 20)
        if json then
            emit({ type = "memdb_search", dir = Memdb.dir(), scanned = scanned, items = hits })
        elseif #hits == 0 then
            print(string.format("no match in %s (%d entries scanned)", Memdb.dir(), scanned))
        else
            for _, r in ipairs(hits) do
                print(string.format("[%s] %s\n  %s", tostring(r.origin or "?"),
                    tostring(r.key), tostring(r.text)))
            end
        end
    else
        local st = Memdb.stats()
        if json then
            emit({ type = "memdb", dir = st.dir, file = st.file, entries = st.entries,
                   by_origin = st.by_origin })
        else
            print("memdb: " .. (st.file or st.dir))
            print(string.format("%d entries", st.entries))
            local names = {}
            for name in pairs(st.by_origin) do names[#names + 1] = name end
            table.sort(names)
            for _, name in ipairs(names) do
                print(string.format("  %-32s %d", name, st.by_origin[name]))
            end
        end
    end
    os.exit(0)
elseif cmd == "--memory-export" or cmd == "--memory-import" then
    local config = require("core.config").load()
    local Memory = require("core.memory")
    local mio = require("core.memory_io")
    local exporting = cmd == "--memory-export"

    -- 子命令级参数（--prefix 可重复 / --all / --dry-run）已由 parse_flags 认领，
    -- 这里只取位置参数：否则 `lite --readonly --memory-export` 会把 --readonly
    -- 当成"unknown option"直接退 2，选项写在子命令前面就等于不能用。
    local flags, pos = parse_flags(rest)
    local path, dry_run, all = pos[1], flags.dry_run or false, flags.all or false
    local prefixes = flags.prefix or {}
    if all and #prefixes == 0 then
        prefixes = { "/agent/knowledge/", "/agent/session/", "/agent/working/" }
    end

    local memory, merr = Memory.new({
        dir = config.memory_dir or config.cwd,
        max_mb = config.memory_mb,
        flush_sec = config.memory_flush,
        readonly = exporting,
    })
    if not memory then
        if json then emit({ type = "error", error = tostring(merr) })
        else io.stderr:write("lite: " .. tostring(merr) .. "\n") end
        os.exit(2)
    end

    if exporting then
        local lines, rows = mio.export_lines(memory, { prefixes = prefixes })
        if path and path ~= "-" then
            local f, ferr = io.open(path, "w")
            if not f then
                io.stderr:write("lite: cannot write " .. tostring(ferr) .. "\n")
                os.exit(2)
            end
            for _, line in ipairs(lines) do f:write(line, "\n") end
            f:close()
        else
            for _, line in ipairs(lines) do print(line) end
        end
        if json then
            emit({ type = "memory_export", dir = memory.dir, file = path, count = #rows })
        elseif path and path ~= "-" then
            io.stderr:write(string.format("exported %d entries -> %s\n", #rows, path))
        end
        memory:close()
        os.exit(0)
    end

    if not path then
        if json then emit({ type = "error", error = "--memory-import needs a file" })
        else io.stderr:write("lite: --memory-import needs a file\n") end
        os.exit(2)
    end
    if memory.readonly then
        local msg = "memory is read-only (another lite holds mem.lock); close it first"
        if json then emit({ type = "error", error = msg })
        else io.stderr:write("lite: " .. msg .. "\n") end
        os.exit(3)
    end
    local rep, ierr = mio.import_file(memory, path, { dry_run = dry_run })
    if not rep then
        if json then emit({ type = "error", error = tostring(ierr) })
        else io.stderr:write("lite: " .. tostring(ierr) .. "\n") end
        os.exit(2)
    end
    if json then
        emit({ type = "memory_import", dir = memory.dir, file = path,
               total = rep.total, added = rep.added, updated = rep.updated,
               skipped = rep.skipped, failed = rep.failed,
               dry_run = rep.dry_run, errors = rep.errors })
    else
        print(string.format("%s %d entries (new %d, overwrite %d), skipped %d, failed %d",
            rep.dry_run and "would import" or "imported",
            rep.total, rep.added, rep.updated, rep.skipped, rep.failed))
        for _, e in ipairs(rep.errors) do io.stderr:write("  " .. e .. "\n") end
    end
    memory:close()
    os.exit(rep.failed > 0 and 1 or 0)
elseif cmd == "--tui" or cmd == "--gui" then
    local flags, pos = parse_flags(rest)
    -- 无子命令时未知选项会落到这里（见上面 SUBCOMMANDS 那段），别静默吞掉
    if #pos > 0 then
        io.stderr:write("lite: ignoring unexpected argument: " .. tostring(pos[1]) .. "\n")
    end
    local config = require("core.config").load()
    if flags.thinking then config.thinking = true end
    if flags.reasoning_effort then config.reasoning_effort = flags.reasoning_effort end
    if flags.sandbox then config.sandbox = "enforce" end
    if flags.approval then config.approval = flags.approval end
    if flags.no_plugins then config.plugins = false end
    if flags.max_turns then config.max_turns = flags.max_turns end
    if flags.debug_log then config.debug_log = flags.debug_log end
    if flags.debug and not config.debug_log then config.debug_log = default_debug_log() end
    if not flags.snapshot and (not config.api_key or config.api_key == "") then
        io.stderr:write("lite: missing DEEPSEEK_API_KEY\n")
        os.exit(2)
    end

    local Context = require("context")
    local Tools = require("core.tools")
    local Session = require("core.session")
    local Provider = require("core.provider")
    local Agent = require("core.agent")
    local Memory = require("core.memory")
    local http = require("core.http")

    local ctx = Context.new({
        cwd = config.cwd,
        model = config.model,
        base_url = config.base_url,
        api_key = config.api_key,
        temperature = config.temperature,
        max_turns = config.max_turns,
        context_chars = config.context_chars,
        context_turns = config.context_turns,
        context_window = config.context_window,
        reserve_tokens = config.reserve_tokens,
        compact = config.compact,
        max_output_tokens = config.max_output_tokens,
        token_budget = config.token_budget,
        thinking = config.thinking,
        reasoning_effort = config.reasoning_effort,
        max_retries = config.max_retries,
        approval = config.approval,
        debug_log = config.debug_log,
    })
    local Debug = require("core.debug")
    local logger = Debug.new(config.debug_log)
    if logger then ctx.settings.debug = logger end
    -- 快照只读不写记忆，也就没必要抢写锁。
    local snapshot_only = flags.snapshot or flags.snapshot_text or flags.snapshot_todo or flags.snapshot_diff
    local memory, merr = Memory.new({
        dir = config.memory_dir or config.cwd,
        max_mb = config.memory_mb,
        flush_sec = config.memory_flush,
        readonly = snapshot_only and true or false,
    })
    if not memory then
        io.stderr:write("lite: " .. tostring(merr) .. "\n")
        os.exit(2)
    end
    -- 快照/验收用的只读实例要在状态栏上区分出来：它不是"降级丢数据"，
    -- 标成 RO! 只会让每张快照都带假警报。
    if snapshot_only then memory.snapshot_only = true end
    if memory.lock_busy and not snapshot_only then
        if allow_readonly(flags) then
            io.stderr:write("lite: memory read-only by request (" .. Memory.lock_message(memory.dir, memory:owner()) .. ")\n")
        else
            io.stderr:write(memory_busy_error(memory))
            memory:close()
            os.exit(3)
        end
    end

    local multi, mlerr = http.multi_new()
    if not multi then
        memory:close()
        io.stderr:write("lite: " .. tostring(mlerr) .. "\n")
        os.exit(2)
    end
    ctx.settings.multi = multi

    local tools = Tools.new({
        cwd = config.cwd,
        memory = memory,
        ctx = ctx,
        sandbox = config.sandbox,
        sandbox_net = config.sandbox_net,
        plugins = config.plugins,
    })

    -- 只从当前目录的 mem.bin 恢复；只有 KV 一条会话都没有时，才由
    -- Session.from_memory 第 3 步从全局 JSONL 备份兜底（mem.bin 损坏/被截断）。
    local prev = Session.from_memory(memory, config.cwd, 5)
    if prev and prev.from_jsonl then
        io.stderr:write("lite: mem.bin has no session, recovered from JSONL backup "
            .. tostring(prev.id) .. " (" .. tostring(prev.path) .. ")\n")
    end
    local restored, restored_id, restored_turn = {}, nil, 0
    if prev then
        restored = prev.messages
        restored_id = prev.id
        restored_turn = prev.turn
    end
    if restored_id then ctx.session.id = restored_id end
    ctx.session.turn = restored_turn or 0
    ctx.session.messages = restored
    memory:ensure_session(ctx.session.id, config.cwd, config.model)
    if tools.todos then tools.todos:load() end

    local msg_count = memory:session_message_count(ctx.session.id)
    local session = Session.new(ctx, { memory = memory, seq = math.max(#ctx.session.messages, msg_count) })
    local agent = Agent.new(ctx, Provider, tools, session, memory)
    -- 恢复会话时把落盘的 usage 接回来，否则状态栏/命中率从 0 开始。
    agent:restore_usage()

    if flags.snapshot then
        local patch = ""
        if flags.snapshot_diff then
            local p = io.popen("cd " .. shq(config.cwd)
                .. " && git --no-pager diff --no-color --no-ext-diff -U3 2>/dev/null", "r")
            if p then patch = p:read("*a") or ""; p:close() end
        end
        local ok, err = require("tui.snapshot").write(flags.snapshot, ctx, {
            messages = restored,
            plugin_errors = tools:plugin_report().errors,
            text = flags.snapshot_text,
            todo = flags.snapshot_todo,
            diff = flags.snapshot_diff,
            diff_patch = patch,
            width = flags.width,
            height = flags.height,
            mem = memory:stats().count or 0,
        })
        memory:close()
        http.multi_free(multi)
        if logger then logger:close() end
        if not ok then
            io.stderr:write("lite snapshot: " .. tostring(err) .. "\n")
            os.exit(1)
        end
        os.exit(0)
    end

    if cmd == "--gui" then
        -- LITE_THEME 覆盖起手色系；空值/未知名交给 gui.theme.palette 回落 M.DEFAULT
        local gok, gerr = require("gui.transcript").run(ctx, {
            agent = agent, theme = os.getenv("LITE_THEME") })
        memory:close()
        http.multi_free(multi)
        if logger then logger:close() end
        if not gok then
            io.stderr:write("lite gui: " .. tostring(gerr) .. "\n")
            os.exit(1)
        end
        os.exit(0)
    end

    -- 上一轮 `/reboot <提示词>`（或 reboot 工具带 prompt）留下的那句话：新进程带
    -- --reboot 起来时一次性取走，优先于默认的「重启成功，继续工作。」
    local reboot_text
    if flags.reboot then reboot_text = require("core.reboot").take(config.cwd) end

    local ok, err = require("tui").run(ctx, agent, memory, {
        multi = multi,
        messages = restored,
        reboot = flags.reboot,
        reboot_text = reboot_text,
        -- --wx / --wx-interval：起手就把「手机微信→本机执行」的常驻轮询拉起来
        -- （等价于在输入框敲 #微信模式）。port 顺手带过去，守护进程派发走同一个 serve。
        wx = flags.wx,
        wx_interval = flags.wx_interval,
        port = flags.port,
    })
    -- shutdown 工具置的 exit 压过 reboot：说了退出就不再 execv，直接 os.exit(0)。
    local reboot = ctx.settings and ctx.settings.reboot and not ctx.settings.exit
    memory:close()
    http.multi_free(multi)
    if logger then logger:close() end
    if not ok then
        io.stderr:write("lite: " .. tostring(err) .. "\n")
        os.exit(1)
    end
    -- `/reboot` 或 reboot 工具置的标记：换一个全新进程，新进程带 --reboot 起来后
    -- 自动重发这句话（`/reboot <提示词>` 给的那句，没给就是默认的「重启成功，继续
    -- 工作。」），所以对话是连着的。
    --
    -- 默认路径是**退出码 75 + 父进程拉起**（tools/lite-lua 监督循环，它导出了
    -- LITE_SUPERVISED=1）：新进程 = 新 Lua 状态，插件清单一类的东西全部重扫，
    -- 而且出错时 tty 一直在 wrapper 手里。只有裸跑（`luajit lua/main.lua`、装了
    -- 二进制但不经 wrapper）才退回原地 execv。
    if reboot then
        -- 提示词落盘必须在换进程之前：wrapper/execv 都只继承旧环境，argv 又会被
        -- `ps` 看见，只有文件能把它带到新进程（见 lua/core/reboot.lua）。
        require("core.reboot").save(ctx.settings.reboot_prompt, config.cwd)
        if os.getenv("LITE_SUPERVISED") == "1" then
            io.stdout:flush()
            io.stderr:flush()
            os.exit(75)
        end
        local rok, rerr = exec_self()
        if not rok then
            io.stderr:write("lite: reboot failed: " .. tostring(rerr) .. "\n")
            os.exit(1)
        end
    end
    os.exit(0)
elseif cmd == "--once" then
    local flags, pos = parse_flags(rest)
    local prompt = pos[1]
    if not prompt or prompt == "" then
        if json then emit({ type = "error", error = "missing prompt" })
        else io.stderr:write("lite: --once requires a prompt\n") end
        os.exit(2)
    end

    local config = require("core.config").load()
    if flags.max_turns then config.max_turns = flags.max_turns end
    if flags.debug_log then config.debug_log = flags.debug_log end
    if flags.debug and not config.debug_log then config.debug_log = default_debug_log() end
    if not config.api_key or config.api_key == "" then
        if json then emit({ type = "error", error = "missing DEEPSEEK_API_KEY" })
        else io.stderr:write("lite: missing DEEPSEEK_API_KEY\n") end
        os.exit(2)
    end

    local Context = require("context")
    local Tools = require("core.tools")
    local Session = require("core.session")
    local Provider = require("core.provider")
    local Agent = require("core.agent")
    local Memory = require("core.memory")

    local ctx = Context.new({
        cwd = config.cwd,
        model = config.model,
        base_url = config.base_url,
        api_key = config.api_key,
        temperature = config.temperature,
        max_turns = config.max_turns,
        context_chars = config.context_chars,
        context_turns = config.context_turns,
        context_window = config.context_window,
        reserve_tokens = config.reserve_tokens,
        compact = config.compact,
        max_output_tokens = config.max_output_tokens,
        token_budget = config.token_budget,
        thinking = config.thinking,
        reasoning_effort = config.reasoning_effort,
        max_retries = config.max_retries,
        approval = config.approval,
        debug_log = config.debug_log,
    })
    local Debug = require("core.debug")
    local logger = Debug.new(config.debug_log)
    if logger then ctx.settings.debug = logger end
    local memory, merr = Memory.new({
        dir = config.memory_dir or config.cwd,
        max_mb = config.memory_mb,
        flush_sec = config.memory_flush,
    })
    if not memory then
        if json then emit({ type = "error", error = tostring(merr) })
        else io.stderr:write("lite: " .. tostring(merr) .. "\n") end
        os.exit(2)
    end
    if memory.lock_busy then
        if allow_readonly(flags) then
            io.stderr:write("lite: memory read-only by request (" .. Memory.lock_message(memory.dir, memory:owner()) .. ")\n")
        else
            io.stderr:write(memory_busy_error(memory))
            memory:close()
            os.exit(3)
        end
    end

    local tools = Tools.new({
        cwd = config.cwd,
        memory = memory,
        ctx = ctx,
        sandbox = config.sandbox,
        sandbox_net = config.sandbox_net,
        plugins = config.plugins,
    })
    -- 与 TUI 路径一致：先登记会话 meta，否则 --once 写进 KV 的 msg/*
    -- 没有 /meta 索引，list_sessions 找不到，下次打开就等于没记录。
    memory:ensure_session(ctx.session.id, config.cwd, config.model)
    local session = Session.new(ctx, { memory = memory })
    local agent = Agent.new(ctx, Provider, tools, session, memory)
    agent:restore_usage()

    if json then
        ctx:on("reasoning", function(text) emit({ type = "reasoning", text = text }) end)
        ctx:on("delta", function(text) emit({ type = "delta", text = text }) end)
        ctx:on("tool_start", function(name, a) emit({ type = "tool_start", name = name, args = a }) end)
        ctx:on("tool_result", function(name, result) emit({ type = "tool_result", name = name, result = result }) end)
        ctx:on("assistant", function(m) emit({ type = "assistant", content = m.content or "" }) end)
        ctx:on("error", function(err) emit({ type = "error", error = tostring(err) }) end)
        ctx:on("compact", function(info)
            emit({
                type = "compact", ok = info.ok, reason = info.reason,
                baseline = info.baseline, stats = info.stats,
                used = info.used, line = info.line,
                dropped = info.dropped, est_tokens = info.est_tokens,
            })
        end)
        ctx:on("turn_limit", function(info)
            emit({
                type = "turn_limit",
                reason = info.reason,
                turns = info.turns,
            })
        end)
        ctx:on("prefix_drop", function(d)
            emit({
                type = "prefix_drop",
                ratio = d.ratio,
                hit = d.hit,
                denom = d.denom,
                prompt = d.prompt,
                prev_prompt = d.prev_prompt,
            })
        end)
        ctx:on("usage", function(u, total)
            emit({
                type = "usage",
                prompt = u.prompt,
                completion = u.completion,
                cache_hit = u.cache_hit,
                cache_miss = u.cache_miss,
                requests = total and total.requests,
                cache_ratio = total and ((total.cache_hit + total.cache_miss) > 0
                    and (total.cache_hit / (total.cache_hit + total.cache_miss)) or nil),
                -- 第二种口径：hit / min(上一轮 prompt, 本轮 prompt)。
                -- cache_ratio 会被每轮新增的工具输出稀释，这个不会。
                reuse = u.reuse,
                prefix_ratio = total and total.prefix_denom and total.prefix_denom > 0
                    and (total.prefix_hit / total.prefix_denom) or nil,
                -- 没有真 usage 的请求（estimated 兜底）不进 cache 两栏，单独报数。
                cache_unknown = u.cache_unknown or nil,
                usage_unknown = total and total.usage_unknown or nil,
                -- cache reset 分账：fold（摘要压缩）/ hard_window（丢弃兜底）/ window（/compact N）。
                -- trim_events/dropped_chars 是位移账（真丢了消息的才算），用来算 miss/位移。
                resets = total and {
                    fold = total.reset_fold or 0,
                    hard_window = total.reset_hard or 0,
                    window = total.reset_window or 0,
                    other = total.reset_other or 0,
                    trim_events = total.trim_events or 0,
                    dropped_chars = total.dropped_chars or 0,
                } or nil,
            })
        end)
    else
        ctx:on("reasoning", function(text)
            io.write("\27[90m", text, "\27[0m")
            io.flush()
        end)
        ctx:on("delta", function(text)
            io.write(text)
            io.flush()
        end)
        ctx:on("tool_start", function(name, a)
            io.write(string.format("\n\n● %s %s\n", name, tostring(a.command or a.path or "")))
            io.flush()
        end)
        ctx:on("tool_result", function(name, result)
            local s = tostring(result or "")
            if #s > 800 then s = s:sub(1, 800) .. "\n..." end
            io.write(s, "\n")
            io.flush()
        end)
        ctx:on("error", function(err)
            io.stderr:write("lite: " .. tostring(err) .. "\n")
        end)
    end

    local text, err = agent:run(prompt)
    if json then
        emit({ type = "done", ok = err == nil, error = err })
    else
        io.write("\n")
        io.flush()
    end
    memory:close()
    if logger then logger:close() end
    if err then os.exit(1) end
    os.exit(0)
else
    if json then emit({ type = "error", error = "unknown argument: " .. tostring(cmd) })
    else
        io.stderr:write("lite: unknown argument: " .. tostring(cmd) .. "\n")
        usage()
    end
    os.exit(1)
end
