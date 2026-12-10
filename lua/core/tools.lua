-- 工具集：bash / read / write / edit / resize / native / todo；文件路径限制在 workspace 内。
local cjson = require("cjson")
local Todos = require("core.todos")
local Sandbox = require("core.sandbox")
local Proc = require("core.proc")
local Text = require("core.text")
local http = require("core.http")
local Memdb = require("core.memdb")

-- 进程内追踪账本（trace.prof）：每个工具调用记一笔耗时/成败/字节。
-- 放在 execute 这一层而不是每个工具里 —— 内置/插件/native 全部走这里，
-- 新增功能天然被追踪，不用记得去埋点。失败静默，不拖慢功能。
local ok_prof, prof = pcall(require, "trace.prof")
if not ok_prof then prof = nil end

-- 路径操作用 libc 直达：realpath/test -d 原先每次都 fork 两个 shell，
-- agent 探索期一次几十次 resolve，代价明显。FFI 不可用时退回 popen。
local ffi_ok, ffi = pcall(require, "ffi")
local C = nil
if ffi_ok then
    local ok = pcall(ffi.cdef, [[
        char *realpath(const char *path, char *resolved_path);
        void free(void *ptr);
        typedef struct __dirstream DIR;
        DIR *opendir(const char *name);
        int closedir(DIR *dirp);
        struct dirent {
            unsigned long d_ino;
            long d_off;
            unsigned short d_reclen;
            unsigned char d_type;
            char d_name[256];
        };
        struct dirent *readdir(DIR *dirp);
    ]])
    if ok then C = ffi.C end
end

local M = {}
M.__index = M

local MAX_OUT = 30000
-- bash 单独一档：编译/测试输出真正的信息常在**尾部**（报错、失败摘要），
-- 只留头部会迫使模型重跑一遍，反而更贵。参考 Pi/Reasonix：头部+尾部双端保留。
local BASH_MAX_OUT = 32768
local IMAGE_MAX = 20 * 1024 * 1024
local READ_MAX_LINES = 2000
local READ_MAX_BYTES = 50 * 1024
local READ_LINE_MAX = 2000
local BUILTIN_TOOLS = {
    bash = true, web = true, read = true, resize = true, native = true,
    write = true, edit = true, remember = true, recall = true, todo = true,
    lua = true, reboot = true, shutdown = true, modes = true,
}

local function shq(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- head+tail 双端保留。只留头部会砍掉编译错误/测试失败摘要，模型必须重跑，
-- 那是"省 token 反而更贵"的典型。marker 里给出原始字节数，让模型知道被截了。
local function truncate_mid(s, cap)
    s = tostring(s or "")
    cap = cap or MAX_OUT
    if #s <= cap then return s end
    -- 先按 2/3 头、1/3 尾切，再生成 marker 并扣掉它占的长度。
    local head = math.floor(cap * 2 / 3)
    local tail = cap - head
    local omitted = #s - head - tail
    local marker = string.format(
        "\n... [truncated %d bytes of %d; narrow the command, or use head/tail] ...\n",
        omitted, #s)
    head = math.max(0, head - math.floor(#marker / 2))
    tail = math.max(0, cap - #marker - head)
    return s:sub(1, head) .. marker .. s:sub(#s - tail + 1)
end

local function truncate(s)
    return truncate_mid(s, MAX_OUT)
end

-- 供 TUI 的异步 bash 路径复用：那一路的 proc 输出原来完全不过限，
-- 一条 `cat 5MB日志` 直接顶满窗口。
function M.limit_output(s, cap)
    return truncate_mid(s, cap or MAX_OUT)
end
M.BASH_MAX_OUT = BASH_MAX_OUT

local function read_file(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, tostring(err) end
    local s = f:read("*a")
    f:close()
    return s
end

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    return size
end

local function is_dir_popen(path)
    local p = io.popen("test -d " .. shq(path) .. " && echo 1 || echo 0")
    if not p then return false end
    local s = p:read("*l")
    p:close()
    return s == "1"
end

local function is_dir(path)
    if C then
        local d = C.opendir(path)
        if d ~= nil then
            C.closedir(d)
            return true
        end
        -- EACCES=13：目录存在但不可读，opendir 也会失败，别误判成文件。
        if ffi.errno() ~= 13 then return false end
    end
    return is_dir_popen(path)
end

local function read_head(path, n)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read(n or 4096)
    f:close()
    return s or ""
end

local function sniff_image(sample)
    if #sample >= 8
        and sample:sub(1, 8) == string.char(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) then
        return "image/png"
    end
    if #sample >= 3 and sample:byte(1) == 0xFF and sample:byte(2) == 0xD8 and sample:byte(3) == 0xFF then
        return "image/jpeg"
    end
    if #sample >= 6 and (sample:sub(1, 6) == "GIF87a" or sample:sub(1, 6) == "GIF89a") then
        return "image/gif"
    end
    if #sample >= 12 and sample:sub(1, 4) == "RIFF" and sample:sub(9, 12) == "WEBP" then
        return "image/webp"
    end
    return nil
end

local function looks_binary(sample)
    if #sample == 0 then return false end
    local bad = 0
    for i = 1, #sample do
        local b = sample:byte(i)
        if b == 0 then return true end
        if b < 9 or (b > 13 and b < 32) then bad = bad + 1 end
    end
    return bad / #sample > 0.3
end

local function split_lines(s)
    local out = {}
    if s == "" then return out end
    local p = 1
    while true do
        local q = s:find("\n", p, true)
        if not q then
            out[#out + 1] = s:sub(p)
            break
        end
        out[#out + 1] = s:sub(p, q - 1)
        p = q + 1
        if p > #s then break end
    end
    return out
end

-- 为一次 edit 生成单 hunk unified diff（带 3 行上下文）。
local function make_edit_diff(root, abs, before, i, old, new)
    local rel = abs
    if root and root ~= "" and abs:sub(1, #root + 1) == root .. "/" then
        rel = abs:sub(#root + 2)
    end

    local before_match = before:sub(1, i - 1)
    local _, nl = before_match:gsub("\n", "")
    local start_line = nl + 1
    local line_start = (before_match:find("\n[^\n]*$") or 0) + 1

    local j = i + #old - 1
    local nl_end = before:find("\n", j, true)
    local line_end = nl_end or #before

    local prefix = before:sub(line_start, i - 1)
    local suffix = before:sub(j + 1, line_end)
    local old_block = before:sub(line_start, line_end)
    local new_block = prefix .. (new or "") .. suffix

    local old_lines = split_lines(old_block)
    local new_lines = split_lines(new_block)
    if new_block == "" then new_lines = {} end

    local all = split_lines(before)
    local ctx_before = {}
    for k = math.max(1, start_line - 3), start_line - 1 do
        if all[k] then ctx_before[#ctx_before + 1] = all[k] end
    end

    local after_start = start_line + #old_lines
    local ctx_after = {}
    for k = after_start, math.min(#all, after_start + 2) do
        if all[k] then ctx_after[#ctx_after + 1] = all[k] end
    end

    local old_start = start_line - #ctx_before
    local old_count = #ctx_before + #old_lines + #ctx_after
    local new_count = #ctx_before + #new_lines + #ctx_after

    local out = {
        "diff --git a/" .. rel .. " b/" .. rel,
        "--- a/" .. rel,
        "+++ b/" .. rel,
        string.format("@@ -%d,%d +%d,%d @@", old_start, old_count, old_start, new_count),
    }
    for _, line in ipairs(ctx_before) do out[#out + 1] = " " .. line end
    for _, line in ipairs(old_lines) do out[#out + 1] = "-" .. line end
    for _, line in ipairs(new_lines) do out[#out + 1] = "+" .. line end
    for _, line in ipairs(ctx_after) do out[#out + 1] = " " .. line end

    return table.concat(out, "\n")
end

local function normalize(path)
    local parts = {}
    for seg in tostring(path):gmatch("[^/]+") do
        if seg == ".." then
            if #parts > 0 then table.remove(parts) end
        elseif seg ~= "." then
            parts[#parts + 1] = seg
        end
    end
    return "/" .. table.concat(parts, "/")
end

local function realpath_popen(path)
    local p = io.popen("realpath -m " .. shq(path) .. " 2>/dev/null", "r")
    if not p then return nil end
    local s = p:read("*l")
    p:close()
    if not s or s == "" then return nil end
    return s
end

local function c_realpath(path)
    local r = C.realpath(path, nil)
    if r == nil then return nil end
    local s = ffi.string(r)
    C.free(r)
    return s
end

-- 等价 `realpath -m`：先试整条路径；不存在就解析最长的已存在祖先，
-- 再把剩余分量按字面拼回去（write/edit 的目标文件通常还不存在）。
local function realpath_ffi(path)
    local ok, r = pcall(c_realpath, path)
    if ok and r then return r end
    local tail = {}
    local p = path
    while #p > 1 do
        local dir, base = p:match("^(.*)/([^/]+)$")
        if not dir or base == "" then break end
        table.insert(tail, 1, base)
        p = dir
        if p == "" then p = "/" end
        local ok2, rr = pcall(c_realpath, p)
        if ok2 and rr then
            if #tail == 0 then return rr end
            return (rr:gsub("/+$", "")) .. "/" .. table.concat(tail, "/")
        end
    end
    return nil
end

local function realpath(path)
    if C and path:sub(1, 1) == "/" then
        local r = realpath_ffi(path)
        if r then return r end
    end
    return realpath_popen(path)
end

function M.new(opts)
    opts = opts or {}
    local cwd = opts.cwd or os.getenv("PWD") or "."
    local self = setmetatable({
        cwd = cwd,
        memory = opts.memory,
        ctx = opts.ctx,
        todos = Todos.new(opts.ctx, opts.memory),
        sandbox = Sandbox.enabled(opts.sandbox),
        sandbox_net = opts.sandbox_net ~= false,
        plugins = opts.plugins ~= false,
        pending_attachment = nil,
    }, M)
    self.real_root = realpath(cwd) or normalize(cwd):gsub("/+$", "")

    local function exists(path)
        local f = io.open(path, "rb")
        if f then f:close(); return true end
        return false
    end
    local root = os.getenv("LITE_ROOT")
    local candidates = {
        root and (root:gsub("/+$", "") .. "/third_party/luajit/src/luajit"),
        normalize(cwd):gsub("/+$", "") .. "/third_party/luajit/src/luajit",
    }
    for _, p in ipairs(candidates) do
        if p and exists(p) then self.luajit = p; break end
    end
    return self
end

function M:_env_prefix()
    if not self.luajit then return "" end
    local dir = self.luajit:match("^(.*)/[^/]+$")
    return "export PATH=" .. shq(dir) .. ":\"$PATH\"; "
        .. "export LITE_LUAJIT=" .. shq(self.luajit) .. "; "
end

function M:take_attachment()
    local att = self.pending_attachment
    self.pending_attachment = nil
    return att
end

function M:resolve(p)
    if not p or p == "" then return nil, "empty path" end
    -- normalize 会丢掉 "."，相对 cwd（如 "."）会变成 "/"；优先用 realpath 结果。
    local root = (self.real_root or normalize(self.cwd)):gsub("/+$", "")
    local abs = p
    if p:sub(1, 1) ~= "/" then abs = root .. "/" .. p end
    abs = normalize(abs)
    if not (abs == root or abs:sub(1, #root + 1) == root .. "/") then
        return nil, "path outside workspace: " .. abs
    end

    -- 防 symlink 越界：解析真实路径后再校验一次。
    local real = realpath(abs) or abs
    local real_root = self.real_root or root
    if real == real_root or real:sub(1, #real_root + 1) == real_root .. "/" then
        return abs
    end
    return nil, "path outside workspace (symlink): " .. real
end

function M:schemas()
    local list = {
        {
            type = "function",
            ["function"] = {
                name = "bash",
                description = "Run a shell command on the host. Network access (curl/wget) is allowed; use bash for builds/tests and live external data. Do not inspect repository files with it unless the user asks about the project. "
                    .. "Short commands (ls, git, grep, cat, one-shot checks) run directly in the foreground: "
                    .. "just call bash and wait. Foreground calls are killed at 120s by default (exit 124) "
                    .. "— if you already know the command takes longer (a build, a test suite, an ffmpeg run), "
                    .. "say so with `timeout` instead of hitting the wall; if you do not know how long it "
                    .. "takes, use background=true: it returns at once with a pid and a log path, and the "
                    .. "command keeps running across turns. Do not background trivially fast commands — it "
                    .. "only adds a second round trip.",
                parameters = {
                    type = "object",
                    properties = {
                        command = { type = "string" },
                        timeout = {
                            type = "integer",
                            description = "Foreground kill budget in seconds, default 120, clamped to "
                                .. "LITE_BASH_MAX (600). Set it when you know the job is long; the "
                                .. "reply names the real value if it got clamped. Ignored with "
                                .. "background=true (that hard cap is LITE_JOB_MAX).",
                        },
                        background = {
                            type = "boolean",
                            description = "true = run detached (nohup) and return pid + log path "
                                .. "immediately instead of waiting. Follow it with "
                                .. "`tail -n 40 <log>` and `cat <rc> 2>/dev/null || echo RUNNING`.",
                        },
                    },
                    required = { "command" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "wait",
                description = "等一件现在还没好的事，醒来把任务描述和提示词交回给自己，"
                    .. "据此自己判断完成没完成、要不要再 wait——这就是「盯住一个长任务直到结束」"
                    .. "的全部机制，不要用 bash sleep（bash 工具 120s 硬超时）。"
                    .. "用它不需要用户开口：跑几分钟的编译/测试/转码、background 起的长活、"
                    .. "盯 serve 日志或远端机器、等某个文件/端口出现，都先 bash 看现状，没好就 wait 一片。"
                    .. "判据：后面还有一步要看/要做、只是现在还没结果；跑完就没有下一步的直接前台跑完。"
                    .. "等待是真阻塞（不占 turn、不冻界面、Esc/Ctrl+C 可中断）。"
                    .. "完成就别再 wait，直接汇报；没完成就再调一次，判据由 prompt 自己定。",
                parameters = {
                    type = "object",
                    properties = {
                        sleep = { type = "integer",
                            description = "等多少秒，默认 10，上限 600" },
                        task = { type = "string",
                            description = "在监视什么任务（每片原样回显，防多片之后忘了在等什么）" },
                        prompt = { type = "string",
                            description = "醒来后给自己看的话：查什么、看到什么算完成、没完成怎么办" },
                    },
                    required = { "task", "prompt" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "lua",
                description = "Run a Lua snippet out-of-process (tools/lua.sh -e, 30s timeout). "
                    .. "The snippet sees `args` (JSON `input`, if given) and can return a value "
                    .. "(tables are JSON-encoded). LuaJIT FFI and bundled cjson are available. "
                    .. "Use it for one-off logic, FFI probing, or data munging without writing files.",
                parameters = {
                    type = "object",
                    properties = {
                        code = { type = "string" },
                        input = {
                            type = "object",
                            description = "optional JSON value exposed to the snippet as `args`",
                        },
                        timeout = {
                            type = "integer",
                            description = "seconds before the snippet is killed (default 30, max 120)",
                        },
                    },
                    required = { "code" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "web",
                description = "Fetch an HTTP(S) URL through the bundled libcurl wrapper (GET, redirects, timeout). "
                    .. "Use only for live external data such as weather/news; never for repository files. "
                    .. "Returns the response body, optionally capped by max_chars.",
                parameters = {
                    type = "object",
                    properties = {
                        url = { type = "string" },
                        max_chars = { type = "integer" },
                    },
                    required = { "url" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "read",
                description = "Read a text file, list a directory, or read an image "
                    .. "(JPEG/PNG/GIF/WebP) in the workspace. Image data is attached "
                    .. "to the conversation for visual understanding. "
                    .. "Use `paths` (array) to read several text files in one call instead of "
                    .. "several turns; images must be read one per call.",
                parameters = {
                    type = "object",
                    properties = {
                        path = { type = "string" },
                        paths = { type = "array", items = { type = "string" } },
                        offset = { type = "integer" },
                        limit = { type = "integer" },
                    },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "ocr",
                description = "OCR an image (Chinese/English, PP-OCRv4). "
                    .. "Path may be in the workspace or temp dirs; set boxes=true for coordinates. "
                    .. "Output keeps line breaks and puts side-by-side panels (screenshots, "
                    .. "two-column pages) in reading order; layout=false forces one space-joined line.",
                parameters = {
                    type = "object",
                    properties = {
                        path = { type = "string" },
                        boxes = { type = "boolean" },
                        layout = { type = "boolean" },
                    },
                    required = { "path" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "resize",
                description = "Resize an image (PNG/JPEG/WebP) in the workspace. "
                    .. "Uses lite's bundled native image library; keeps aspect ratio "
                    .. "unless force is true and both width and height are given.",
                parameters = {
                    type = "object",
                    properties = {
                        path = { type = "string" },
                        width = { type = "integer" },
                        height = { type = "integer" },
                        output = { type = "string" },
                        force = { type = "boolean" },
                    },
                    required = { "path" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "native",
                description = "Self-extend: build/run a C/C++ helper .so in helper/ via LuaJIT FFI, "
                    .. "or wrap it as a Lua tool. C ABI: char *lite_helper(const char *input) and "
                    .. "optional void lite_helper_free(char *out); input/output are UTF-8 strings "
                    .. "(usually JSON). wrap writes helper/<name>.lua + schema so it becomes callable.",
                parameters = {
                    type = "object",
                    properties = {
                        action = { type = "string", enum = { "build", "run", "wrap", "remove", "list" } },
                        name = { type = "string" },
                        code = { type = "string" },
                        lang = { type = "string", enum = { "c", "c++" } },
                        libs = { type = "array", items = { type = "string" } },
                        input = { type = "string" },
                        lua = { type = "string" },
                        description = { type = "string" },
                        parameters = { type = "object" },
                        scope = { type = "string", enum = { "local", "global" } },
                    },
                    required = { "action" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "write",
                description = "Write a text file in the workspace. append=true adds to the end "
                    .. "instead of replacing, for writing long files in several calls.",
                parameters = {
                    type = "object",
                    properties = {
                        path = { type = "string" },
                        content = { type = "string" },
                        append = {
                            type = "boolean",
                            description = "append to the file instead of overwriting (default false)",
                        },
                    },
                    required = { "path", "content" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "edit",
                description = "Replace the first occurrence of old text with new text.",
                parameters = {
                    type = "object",
                    properties = {
                        path = { type = "string" },
                        old = { type = "string" },
                        new = { type = "string" },
                    },
                    required = { "path", "old", "new" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "remember",
                description = "Save a long-term fact to local context memory.",
                parameters = {
                    type = "object",
                    properties = {
                        key = { type = "string" },
                        content = { type = "string" },
                        tags = { type = "array", items = { type = "string" } },
                    },
                    required = { "key", "content" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "recall",
                description = "查记忆：关键词打分召回，无时序、按分数排序、结果被截断。"
                    .. "【和 history 二选一】要一句孤立的事实/已定结论 → 用它；"
                    .. "要顺序、要连续脉络、要「我上一条说了什么 / 之后又说了什么」→ 用 history。"
                    .. "它答不了「按什么顺序发生」——返回的碎片里没有时间先后。"
                    .. "典型用法：用户说 上次/之前 提到的那条具体结论、核对一条旧结论。"
                    .. "turn 条目形如「问 => 答」，那是**当时的回答**，不是现行事实，可能早已过期。"
                    .. "kind 收窄层级（fact/epoch/working/turn/user）：已定结论用 fact。",
                parameters = {
                    type = "object",
                    properties = {
                        query = { type = "string" },
                        limit = { type = "integer" },
                        item_chars = { type = "integer" },
                        max_chars = { type = "integer" },
                        kind = { type = "string",
                            description = "只召回某一层：fact | epoch | working | turn | user" },
                        transcript = { type = "boolean",
                            description = "额外捞原始 msg/ 原文（900 字/条、总 4000 字）。默认关："
                                .. "要原文按顺序读历史用 history" },
                    },
                    required = { "query" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "history",
                description = "按顺序读原始对话（不是搜索）：默认最近 limit 条，offset 往前翻，role 过滤 "
                    .. "user/assistant/tool。【和 recall 二选一】要顺序、要脉络、要「用户最初的原话是什么」"
                    .. "「我上一条说了什么」→ 用它（条目自带时间戳，能看出先后）；"
                    .. "只要一句打完分的事实/结论 → 用 recall。"
                    .. "翻更早的上下文、核对旧答话、review 进度，默认都是它。",
                parameters = {
                    type = "object",
                    properties = {
                        limit = { type = "integer", description = "条数，默认 40" },
                        offset = { type = "integer",
                            description = "从末尾往前跳过多少条（翻更早的），默认 0" },
                        role = { type = "string",
                            description = "只取某一角色：user | assistant | tool" },
                        session_id = { type = "string", description = "默认当前会话" },
                        item_chars = { type = "integer", description = "单条上限，默认 4000" },
                        max_chars = { type = "integer", description = "总量上限，默认 30000" },
                    },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "todo",
                description = "Replace the task list for multi-step work. Provide the full list.",
                parameters = {
                    type = "object",
                    properties = {
                        items = {
                            type = "array",
                            items = {
                                type = "object",
                                properties = {
                                    content = { type = "string" },
                                    status = {
                                        type = "string",
                                        enum = { "pending", "in_progress", "completed", "cancelled" },
                                    },
                                },
                                required = { "content", "status" },
                            },
                        },
                    },
                    required = { "items" },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "compact",
                description = "Fold the middle of this session into a short briefing right now, "
                    .. "instead of waiting for the automatic trigger. Use it when a sub-task is "
                    .. "finished and the raw output behind you (big tool dumps, dead-end debugging) "
                    .. "will not be referenced again: that text is charged on every request until "
                    .. "something compresses it. Costs one summarizer call and resets the prompt "
                    .. "cache prefix once, so call it at a natural boundary, not repeatedly. It only "
                    .. "shrinks the window sent to the model — session messages and memory are kept, "
                    .. "so `recall`/`history` still find the original text. Refuses (with a reason) "
                    .. "when the foldable region is too small to be worth it. Nothing to configure: "
                    .. "the split between briefing and verbatim tail is the same one autocompaction uses.",
                parameters = {
                    type = "object",
                    properties = {
                        keep_turns = {
                            type = "integer",
                            description = "How many recent user turns to keep verbatim. Omit for "
                                .. "the session default (settings.context_turns). 1 keeps only what "
                                .. "you are working on now and folds everything before it.",
                        },
                        note = {
                            type = "string",
                            description = "What the briefing must preserve, e.g. \"the failing "
                                .. "test names and the fix still pending\". Goes into the "
                                .. "summarizer's instructions, not the transcript.",
                        },
                    },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "reboot",
                description = "Restart lite as a brand-new process (same terminal, same "
                    .. "session) so tools frozen at startup reload: new helper/*.lua plugins "
                    .. "and freshly built .so files appear in the tool list. Call it as the "
                    .. "last action of a turn; the restarted process auto-sends "
                    .. "\"重启成功，继续工作。\" and you continue with the same history. "
                    .. "Write todo/remember first — anything only in context survives, but "
                    .. "act as if the next turn starts fresh.",
                parameters = {
                    type = "object",
                    properties = {
                        prompt = {
                            type = "string",
                            description = "Optional first message for the restarted process "
                                .. "(takes priority over the default \"重启成功，继续工作。\").",
                        },
                    },
                },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "shutdown",
                description = "Exit the lite process for good (no restart, unlike reboot). "
                    .. "The session, memory and todo stay on disk and `lite` resumes them "
                    .. "next time; only this process ends. Call it as the last action of a "
                    .. "turn, after writing anything the task still needs into todo/remember. "
                    .. "Use it when the work is done or when the user asked to stop — not as "
                    .. "a way to escape a failing tool.",
                parameters = { type = "object", properties = {} },
            },
        },
        {
            type = "function",
            ["function"] = {
                name = "modes",
                description = "Switch off interactive TUI modes (wx/微信, voice/语音). "
                    .. "`mode` is the only parameter: it turns a mode off, nothing else. "
                    .. "This is NOT a channel for reporting 'done / not done yet' — the "
                    .. "monitor and watchdog modes are deleted and nothing reads a verdict "
                    .. "any more. Same as the user typing `#退出`. Does NOT exit the "
                    .. "process (that is `shutdown`) and does not stop your own turn.",
                parameters = {
                    type = "object",
                    properties = {
                        mode = {
                            type = "string",
                            description = "wx(微信) / voice(语音) / all; comma-separated "
                                .. "is accepted (e.g. \"wx,voice\"). Omit = all.",
                        },
                    },
                },
            },
        },
    }
    for _, schema in ipairs(self:_helper_schemas()) do
        list[#list + 1] = schema
    end
    return list
end

-- 三条 bash 通道（同步 / TUI 异步 / 后台 nohup）共用同一套包装：
-- env 前缀 + 可选沙箱。返回要执行的命令行，或 nil+错误。
function M:_shell_cmd(command)
    local command2 = self:_env_prefix() .. command
    if self.sandbox then
        local wrapped, serr = Sandbox.wrap(command2, {
            cwd = self.real_root or normalize(self.cwd),
            network = self.sandbox_net,
        })
        if not wrapped then return nil, serr end
        return wrapped
    end
    return "bash -lc " .. shq(command2)
end

-- TUI 异步通道：和 M:bash 同一个 timeout 口径，否则「timeout=300」只在不带 TUI 时生效，
-- 而 TUI 才是日常那条路（Proc 到点 killpg，exit_code=124）。
function M:start_bash(command, args)
    local run, err = self:_shell_cmd(command)
    if not run then return nil, err end
    local sec, clamped = M.bash_sec(type(args) == "table" and args.timeout or nil)
    local proc = Proc.new(run, { timeout = sec })
    if proc then
        proc.bash_sec = sec
        proc.bash_clamped = clamped
    end
    return proc
end

-- 退出码 → 一句话语义：模型不用猜 124/127 是什么。
-- sec 是本次实际的超时值（前台 120s / 后台 LITE_JOB_MAX）：硬编码会让提示语说假话。
function M.exit_note(rc, sec)
    rc = tonumber(rc)
    if not rc or rc == 0 then return "" end
    if rc == 124 then
        return "\n[exit 124: timed out (" .. tostring(sec or 120) .. "s)]"
    end
    if rc == 126 then return "\n[exit 126: cannot execute (permission denied)]" end
    if rc == 127 then return "\n[exit 127: command not found]" end
    return "\n[exit " .. tostring(rc) .. "]"
end

-- wait：在当前上下文里等一段，醒来把 task/prompt 交回自己。
--
-- 为什么不是 `bash sleep 300`：bash 工具是 `timeout 120` 硬超时（见 M:bash），
-- 300 直接被 exit 124 杀掉；而且它只回一段空输出，等完了上下文里没有任何
-- 「我在盯什么」的痕迹。这里两件事都补上：时长可到 LITE_WAIT_MAX，醒来的
-- 返回值自带任务描述与下一步提示词。
--
-- 也**不设判据**：完成没完成由模型照着 prompt 自己看（这是 aa43afe 删掉
-- monitor 之后唯一值得留的部分——判断在模型手里，外层不猜、不记账、不注入）。
-- 等多久、要不要再来一片，全部由模型的下一轮决定；Esc 随时中断。
-- 默认只给 10s：人肉盯一个正在跑的东西时，「先等一小片再看一眼」远比「闭眼睡
-- 5 分钟」便宜——等太久会把「已经好了」白白拖成 300s 的延迟（实测：scp 22M 只花
-- 2.1s，我却连着两片 300s 睡过去）。要长等就显式给 sleep，别让缺省替人决定。
M.WAIT_SEC = tonumber(os.getenv("LITE_WAIT_SEC") or "") or 10
M.WAIT_MAX = tonumber(os.getenv("LITE_WAIT_MAX") or "") or 600

-- 归一化 sleep：缺省 WAIT_SEC，夹到 [1, WAIT_MAX]，第二个返回值说明有没有被夹
-- （夹了必须说出来，否则模型以为自己等了 9999 秒）。
function M.wait_sec(v)
    local want = tonumber(v)
    local clamped = false
    local n = want
    if not n then n = M.WAIT_SEC end
    if n > M.WAIT_MAX then n, clamped = M.WAIT_MAX, true end
    if n < 1 then n, clamped = 1, want ~= nil and want < 1 end
    return math.floor(n), clamped
end

-- tag 区分发起点：`wait`（模型自己调的，醒来是工具结果）/ `#wait`（人敲的，醒来是
-- 用户消息）。**形状完全相同**——同形态换的是「谁在等」，不是两套回显。
function M:wait_result(sec, args, clamped, tag)
    local label = tag or "wait"
    local task = tostring(args.task or "")
    local prompt = tostring(args.prompt or "")
    local lines = {
        string.format("[%s] 已等 %ds 醒来。任务：%s", label, sec, task),
        "现在：" .. prompt,
    }
    if clamped then
        -- 报的必须是**真被夹的那一头**：工具给 args.sleep、`#wait` 给 args.want；
        -- 只读 sleep 会把 `#wait 0`/`#wait 9999` 一律说成「夹到上限 600s」（三个数全错）。
        local want = tonumber(args.sleep or args.want)
        if want and want < sec then
            lines[#lines + 1] = string.format(
                "（请求的 sleep=%s 太小，按下限 %ds 等）", tostring(want), sec)
        else
            lines[#lines + 1] = string.format(
                "（请求的 sleep=%s 被夹到上限 %ds，LITE_WAIT_MAX 可改）",
                tostring(args.sleep or args.want or "?"), sec)
        end
    end
    return table.concat(lines, "\n")
end

-- 异步通道：agent 在协程里 yield{kind="proc"}，loop 的 poll 推进，Esc 走 proc:cancel()。
function M:start_wait(args)
    if tostring(args.task or "") == "" then return nil, "wait needs task" end
    if tostring(args.prompt or "") == "" then return nil, "wait needs prompt" end
    local sec = M.wait_sec(args.sleep)
    local proc, err = Proc.new("sleep " .. tostring(sec), { timeout = sec + 60 })
    if not proc then return nil, err end
    proc.wait_sec = sec
    return proc
end

-- 同步通道（--once / serve / 无 TUI）：真阻塞，语义与异步一致。
function M:wait(args)
    if tostring(args.task or "") == "" then return "error: wait needs task" end
    if tostring(args.prompt or "") == "" then return "error: wait needs prompt" end
    local sec, clamped = M.wait_sec(args.sleep)
    os.execute("sleep " .. tostring(sec))
    return self:wait_result(sec, args, clamped)
end

-- 后台长跑：nohup + setsid 拉进自己的会话，立刻返回 pid / 日志路径，命令跨轮继续跑。
--
-- 为什么不是把前台的 120s 调大：调大只是把墙往后挪，模型照样只能靠撞墙知道上限；
-- 而且 SIGKILL 打断编译会留下半写的 .o、没 flush 的输出（proc.lua:poll 的 timeout 分支）。
-- 后台模式两件事一起避开：不受前台超时约束，输出直接落盘，随时 tail，退出码也在盘上。
M.BASH_SEC = 120
-- 自己能报的时长上限：模型知道要在跑 5 分钟的编译，就该说 300，而不是撞 120s 的墙
-- 再退回 background。夹到 [1, LITE_BASH_MAX]，夹了要说出来（说假话比不报更糟）。
M.BASH_MAX = tonumber(os.getenv("LITE_BASH_MAX") or "") or 600

-- 归一化前台超时：缺省 BASH_SEC，夹到 [1, BASH_MAX]，第二个返回值说明夹没夹。
function M.bash_sec(v)
    local want = tonumber(v)
    local clamped = false
    local n = want
    if not n then n = M.BASH_SEC end
    if n > M.BASH_MAX then n, clamped = M.BASH_MAX, true end
    if n < 1 then n, clamped = 1, want ~= nil and want < 1 end
    return math.floor(n), clamped
end

-- 模型经常把布尔写成字符串（"true"/"1"），只认 `== true` 会静默退回前台。
function M.flag(v)
    if v == true then return true end
    if type(v) == "number" then return v ~= 0 end
    if type(v) == "string" then
        local s = v:lower()
        return s == "true" or s == "1" or s == "yes"
    end
    return false
end

M.JOB_DIR = os.getenv("LITE_JOB_DIR") or ((os.getenv("TMPDIR") or "/tmp") .. "/lite-jobs")
M.JOB_MAX = tonumber(os.getenv("LITE_JOB_MAX") or "") or 3600
local job_seq = 0

-- LuaJIT 没有 os.getpid；日志名带自己的 pid，多实例同秒起任务才不会撞名。
local function self_pid()
    local f = io.open("/proc/self/stat", "rb")
    if not f then return 0 end
    local s = f:read("*l") or ""
    f:close()
    return tonumber(s:match("^(%d+)")) or 0
end

-- 同步返回。注意它**不 yield proc**：整条命令已经 detach 到自己的会话，
-- 前台再 poll 它没有任何意义（那才是原来 120s 一到就 killpg 的来路）。
function M:bash_background(command)
    if tostring(command or "") == "" then return "error: background needs command" end
    local cmd, err = self:_shell_cmd(command)
    if not cmd then return "error: " .. tostring(err) end

    local dir = M.JOB_DIR
    -- 顺手清两天前的旧日志（只在这个目录里，别处不碰），否则 /tmp 会一直长。
    os.execute("mkdir -p " .. shq(dir) .. " 2>/dev/null; "
        .. "find " .. shq(dir) .. " -maxdepth 1 -type f -mmin +2880 -delete 2>/dev/null")
    job_seq = job_seq + 1
    local base = string.format("%s/j%d-%d-%d", dir, self_pid(), os.time(), job_seq)
    local log, rcfile = base .. ".log", base .. ".rc"
    local script = "{\ntimeout " .. tostring(M.JOB_MAX) .. " " .. cmd .. "\n} > " .. shq(log)
        .. " 2>&1\necho $? > " .. shq(rcfile)
    local p = io.popen(
        "setsid nohup bash -c " .. shq(script) .. " </dev/null >/dev/null 2>&1 & echo $!", "r")
    if not p then return "error: cannot start background job" end
    local pid = tonumber(p:read("*l") or "")
    p:close()
    if not pid then return "error: cannot read background pid" end

    return table.concat({
        string.format("background job started (pid %d) — it keeps running after this call.", pid),
        "log: " .. log,
        "exit code: " .. rcfile .. " (file absent = still running)",
        string.format("hard cap: %ds (LITE_JOB_MAX), then exit 124", M.JOB_MAX),
        string.format("follow: bash(\"tail -n 40 %s\") · still running? "
            .. "bash(\"cat %s 2>/dev/null || echo RUNNING\")", log, rcfile),
    }, "\n")
end

function M:bash(command, args)
    args = type(args) == "table" and args or {}
    if M.flag(args.background) then
        return self:bash_background(command)
    end
    local cmd, serr = self:_shell_cmd(command)
    if not cmd then return "error: " .. tostring(serr) end

    local sec, clamped = M.bash_sec(args.timeout)
    local p = io.popen("timeout " .. tostring(sec) .. " " .. cmd
        .. " 2>&1; echo __lite_rc=$?", "r")
    if not p then return "error: cannot start bash" end
    local out = p:read("*a") or ""
    p:close()
    local rc = tonumber(out:match("__lite_rc=(%d+)%s*$"))
    if rc then out = out:gsub("__lite_rc=%d+%s*$", "") end
    if not rc then
        out = out .. "\n[exit nonzero]"
    else
        out = out .. M.exit_note(rc, sec)
    end
    -- 夹了必须说出来：不报的话模型以为给了 3600s、实际 600s，下一条还会踩同一个坑。
    if clamped then
        out = out .. string.format("\n[timeout %s clamped to %ds: max is LITE_BASH_MAX=%ds]",
            tostring(args.timeout), sec, M.BASH_MAX)
    end
    return truncate_mid(out, BASH_MAX_OUT)
end

local function read_dir_popen(abs, offset, limit)
    local p = io.popen("ls -1ap " .. shq(abs) .. " 2>&1", "r")
    if not p then return "error: cannot list directory: " .. abs end
    local items = {}
    for line in p:lines() do
        if line ~= "./" and line ~= "../" then items[#items + 1] = line end
    end
    p:close()

    local first = math.max(1, tonumber(offset) or 1)
    local lim = tonumber(limit) or READ_MAX_LINES
    local out = {}
    for i = first, math.min(#items, first + lim - 1) do
        out[#out + 1] = items[i]
    end
    return table.concat(out, "\n") .. string.format("\n(%d entries)", #items)
end

local function read_dir(abs, offset, limit)
    local items
    if C then
        local d = C.opendir(abs)
        if d ~= nil then
            items = {}
            while true do
                local ent = C.readdir(d)
                if ent == nil then break end
                local name = ffi.string(ent.d_name)
                if name ~= "." and name ~= ".." then
                    -- d_type: DT_DIR=4；DT_UNKNOWN=0 时按文件处理（不追 stat，避免额外 syscall）。
                    if ent.d_type == 4 then name = name .. "/" end
                    items[#items + 1] = name
                end
            end
            C.closedir(d)
            table.sort(items)
        end
    end
    if not items then return read_dir_popen(abs, offset, limit) end

    local first = math.max(1, tonumber(offset) or 1)
    local lim = tonumber(limit) or READ_MAX_LINES
    local out = {}
    for i = first, math.min(#items, first + lim - 1) do
        out[#out + 1] = items[i]
    end
    return table.concat(out, "\n") .. string.format("\n(%d entries)", #items)
end

local function read_text(abs, offset, limit)
    local s, err = read_file(abs)
    if not s then return "error: " .. err end
    local first = math.max(1, tonumber(offset) or 1)
    local lim = tonumber(limit) or READ_MAX_LINES
    local total, count, bytes, more = 0, 0, 0, false
    local out = {}

    for line in (s .. "\n"):gmatch("(.-)\n") do
        total = total + 1
        if total >= first and count < lim then
            local text = line
            if #text > READ_LINE_MAX then text = text:sub(1, READ_LINE_MAX) .. " ..." end
            local item = string.format("%d: %s", total, text)
            if bytes + #item + 1 > READ_MAX_BYTES then
                more = true
                break
            end
            out[#out + 1] = item
            bytes = bytes + #item + 1
            count = count + 1
        end
        if count >= lim then
            more = true
            break
        end
    end

    local res = table.concat(out, "\n")
    if more then
        res = res .. string.format("\n\n(Showing lines %d-%d. Use offset=%d to continue.)",
            first, first + count - 1, first + count)
    else
        res = res .. string.format("\n\n(End of file - total %d lines)", total)
    end
    return res
end

local function read_roots()
    local env = os.getenv("LITE_READ_DIRS")
    local raw
    if env ~= nil then
        raw = {}
        for part in env:gmatch("[^:]+") do raw[#raw + 1] = part end
    else
        raw = { os.getenv("TMPDIR") or "/tmp", "/tmp", "/var/tmp" }
    end
    local out, seen = {}, {}
    for _, path in ipairs(raw) do
        local root = normalize(path):gsub("/+$", "")
        if root ~= "" and not seen[root] then
            seen[root] = true
            out[#out + 1] = root
        end
    end
    return out
end

function M:_resolve_external_image(path)
    if not path or path:sub(1, 1) ~= "/" then return nil end
    local real = realpath(path) or normalize(path)
    for _, root in ipairs(read_roots()) do
        if real == root or real:sub(1, #root + 1) == root .. "/" then
            local head = read_head(real, 16) or ""
            if sniff_image(head) then return real end
        end
    end
    return nil
end

function M:web(url, max_chars)
    url = tostring(url or "")
    if not url:match("^https?://") then
        return "error: web URL must start with http:// or https://"
    end
    local rc, status, body = http.get(url, {}, 1024 * 1024)
    if rc ~= 0 then return "error: web request failed: " .. tostring(body) end
    if status ~= 200 then
        return string.format("error: HTTP %d: %s", status, tostring(body):sub(1, 500))
    end
    local cap = tonumber(max_chars) or 12000
    if #body > cap then body = body:sub(1, cap) .. "\n... [web truncated]" end
    return body
end

-- 一轮里要读好几个文件时，别来回四五趟：一次拿全，省掉 N-1 次往返。
-- 图片只能单读（附件队列只有一个槽），批里出现图片会标注出来。
function M:read_many(paths, offset, limit)
    if type(paths) ~= "table" then paths = { paths } end
    local out = {}
    for i = 1, #paths do
        local p = tostring(paths[i])
        local one = self:read(p, offset, limit)
        if self.pending_attachment then
            one = one .. "\n[image attached; a batch keeps only the last image, read images one per call]"
        end
        out[#out + 1] = string.format("=== %s ===\n%s", p, one)
    end
    if #out == 0 then return "error: read needs path or paths" end
    return table.concat(out, "\n")
end

function M:read(path, offset, limit)
    local abs, err = self:resolve(path)
    if not abs then
        abs = self:_resolve_external_image(path)
        if not abs then return "error: " .. err end
    end

    if is_dir(abs) then return read_dir(abs, offset, limit) end

    local size = file_size(abs)
    if not size then return "error: cannot stat file: " .. abs end

    local head = read_head(abs, 4096) or ""
    if head:sub(1, 4) == "%PDF" then
        return "error: PDF read is not supported by this model; convert it to an image or text"
    end

    local mime = sniff_image(head)
    if mime then
        if size > IMAGE_MAX then
            return string.format("error: image too large (%d bytes > %d)", size, IMAGE_MAX)
        end
        local bytes, rerr = read_file(abs)
        if not bytes then return "error: " .. rerr end
        self.pending_attachment = {
            mime = mime,
            data = Text.base64(bytes),
            path = abs,
            size = size,
        }
        return string.format("Image read successfully: %s (%s, %d bytes)", abs, mime, size)
    end

    if looks_binary(head) then
        return "error: cannot read binary file: " .. abs
    end
    return read_text(abs, offset, limit)
end

function M:ocr(path, boxes, layout)
    local abs, err = self:resolve(path)
    if not abs then
        abs = self:_resolve_external_image(path)
        if not abs then return "error: " .. err end
    end
    if is_dir(abs) then return "error: cannot OCR a directory: " .. abs end
    if not file_size(abs) then return "error: cannot stat file: " .. abs end

    if self.ocr_module == nil then
        local ok, mod = pcall(require, "ffi.ocr")
        self.ocr_module = ok and mod or false
    end
    if not self.ocr_module then return "error: OCR module not available" end
    local ready, rerr = self.ocr_module.ready()
    if not ready then return "error: OCR unavailable: " .. tostring(rerr) end

    local text, list, terr = self.ocr_module.text(abs, { layout = layout })
    if terr then return "error: OCR failed: " .. tostring(terr) end
    if boxes then
        return text .. "\n\n" .. cjson.encode(list or {})
    end
    if text == "" then return "(no text detected)" end
    return text
end

function M:_command_backend()
    if self.image_backend ~= nil then return self.image_backend or nil end
    local function ok(cmd)
        local rc = os.execute(cmd .. " >/dev/null 2>&1")
        return rc == 0 or rc == true
    end
    if ok("python3 -c 'import PIL'") then
        self.image_backend = "pil"
    elseif ok("command -v convert") then
        self.image_backend = "convert"
    elseif ok("command -v magick") then
        self.image_backend = "magick"
    elseif ok("command -v ffmpeg") then
        self.image_backend = "ffmpeg"
    else
        self.image_backend = false
    end
    return self.image_backend or nil
end

function M:_native_image_modules()
    if self.image_native ~= nil then return self.image_native end
    local mods = {}
    local ok, Lite = pcall(require, "ffi.image")
    if ok and Lite.available() then
        mods[#mods + 1] = { name = "lite_image", mod = Lite }
    end
    local ok2, Magick = pcall(require, "ffi.magick")
    if ok2 and Magick.available() then
        mods[#mods + 1] = { name = "magick", mod = Magick }
    end
    self.image_native = mods
    return mods
end

-- 输出路径许可：workspace 内任意位置，或白名单临时目录（与 read 的图片白名单一致）。
-- 截图默认落在 $TMPDIR，缩放产物也要能留在同一处，否则 /tmp 的图每次都得
-- 搬回仓库才能缩，既多余又污染工作区。
function M:_resolve_output(p)
    local abs = self:resolve(p)
    if abs then return abs end
    if not p or p:sub(1, 1) ~= "/" then return nil end
    local real = realpath(p) or normalize(p)
    for _, root in ipairs(read_roots()) do
        if real == root or real:sub(1, #root + 1) == root .. "/" then return real end
    end
    return nil
end

function M:resize(path, width, height, output, force)
    -- 输入允许白名单临时目录里的图片（与 read 一致）：截图先落在
    -- $TMPDIR/lite-shot/，需要缩到合适尺寸再喂给模型。
    local abs, err = self:resolve(path)
    if not abs then
        abs = self:_resolve_external_image(path)
        if not abs then return "error: " .. err end
    end
    if is_dir(abs) then return "error: cannot resize a directory: " .. abs end
    if not file_size(abs) then return "error: cannot stat file: " .. abs end

    local w = tonumber(width)
    local h = tonumber(height)
    if w and w <= 0 then w = nil end
    if h and h <= 0 then h = nil end
    if not w and not h then return "error: width or height is required" end
    if w then w = math.floor(w) end
    if h then h = math.floor(h) end

    local out_abs
    if output and output ~= "" then
        out_abs = self:_resolve_output(output)
        if not out_abs then return "error: output must be inside workspace or a temp dir: " .. output end
    else
        local dir, base, ext = abs:match("^(.*)/([^/]+)%.([%w]+)$")
        if not dir then return "error: cannot derive output path; pass output" end
        out_abs = string.format("%s/%s-%sx%s.%s", dir, base,
            w and tostring(w) or "auto", h and tostring(h) or "auto", ext)
        out_abs = self:_resolve_output(out_abs)
        if not out_abs then
            -- 理论上不可达（派生路径与输入同目录，输入已通过白名单校验）
            local root = self.real_root or (realpath(self.cwd) or normalize(self.cwd)):gsub("/+$", "")
            out_abs = string.format("%s/artifacts/resized/%s-%sx%s.%s", root, base,
                w and tostring(w) or "auto", h and tostring(h) or "auto", ext)
            os.execute("mkdir -p " .. shq(root .. "/artifacts/resized") .. " 2>/dev/null")
        end
    end
    if out_abs == abs then
        return "error: output path equals input; choose a different output"
    end

    local errors = {}
    for _, item in ipairs(self:_native_image_modules()) do
        local ok, nerr = item.mod.resize(abs, out_abs, w or 0, h or 0, force)
        if ok and file_size(out_abs) then
            return string.format("resized %s -> %s (%s)", abs, out_abs,
                (w and tostring(w) or "auto") .. "x" .. (h and tostring(h) or "auto"))
        end
        errors[#errors + 1] = item.name .. ": " .. tostring(nerr)
        os.remove(out_abs)
    end

    local backend = self:_command_backend()
    if not backend then
        if #errors > 0 then return "error: " .. table.concat(errors, "; ") end
        return "error: no image backend available (need liblite_image, ImageMagick, Python PIL, or ffmpeg)"
    end

    local command
    if backend == "pil" then
        local script = table.concat({
            "import sys",
            "from PIL import Image",
            "s=Image.open(sys.argv[1])",
            "w=int(sys.argv[3]); h=int(sys.argv[4]); force=sys.argv[5]=='1'",
            "if force and w>0 and h>0:",
            " s=s.resize((w,h))",
            "else:",
            " tw=w if w>0 else 10**9; th=h if h>0 else 10**9",
            " r=min(tw/s.width, th/s.height)",
            " s=s.resize((max(1,round(s.width*r)), max(1,round(s.height*r))))",
            "s.save(sys.argv[2])",
        }, "\n")
        command = string.format("python3 -c %s %s %s %d %d %s",
            shq(script), shq(abs), shq(out_abs), w or 0, h or 0,
            (force and w and h) and "1" or "0")
    else
        local geometry
        if w and h then
            geometry = w .. "x" .. h
        elseif w then
            geometry = w .. "x"
        else
            geometry = "x" .. h
        end
        if backend == "convert" or backend == "magick" then
            local exe = backend == "convert" and "convert" or "magick"
            if force and w and h then geometry = geometry .. "!" end
            command = string.format("%s %s -resize %s %s",
                exe, shq(abs), shq(geometry), shq(out_abs))
        else
            local scale
            if w and h then
                scale = w .. ":" .. h
                if not force then
                    scale = scale .. ":force_original_aspect_ratio=decrease"
                end
            elseif w then
                scale = w .. ":-1"
            else
                scale = "-1:" .. h
            end
            command = string.format("ffmpeg -y -v error -i %s -vf %s %s",
                shq(abs), shq("scale=" .. scale), shq(out_abs))
        end
    end

    local run = self:bash(command)
    if not file_size(out_abs) then
        errors[#errors + 1] = backend .. ": " .. tostring(run)
        return "error: resize failed: " .. table.concat(errors, "; ")
    end
    return string.format("resized %s -> %s (%s)", abs, out_abs,
        (w and tostring(w) or "auto") .. "x" .. (h and tostring(h) or "auto"))
end

local NATIVE_ABI = "char *lite_helper(const char *input); void lite_helper_free(char *out);"

local function lite_root_dir()
    local root = os.getenv("LITE_ROOT")
    if not root or root == "" then return nil end
    return normalize(root):gsub("/+$", "")
end

local function write_abs(path, content)
    local dir = path:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then os.execute("mkdir -p " .. shq(dir)) end
    local f, err = io.open(path, "wb")
    if not f then return nil, tostring(err) end
    f:write(content or "")
    f:close()
    return true
end

function M:_helper_roots()
    local roots = {}
    if not self.plugins then return roots end
    local local_dir = normalize(self.cwd):gsub("/+$", "") .. "/helper"
    roots[#roots + 1] = { scope = "local", dir = local_dir }
    local root = lite_root_dir()
    if root then
        local global_dir = root .. "/helper"
        if global_dir ~= local_dir then
            roots[#roots + 1] = { scope = "global", dir = global_dir }
        end
    end
    return roots
end

function M:_helper_root(scope)
    scope = scope or "local"
    for _, root in ipairs(self:_helper_roots()) do
        if root.scope == scope then return root end
    end
    return nil, "unknown helper scope: " .. tostring(scope)
end

function M:_helper_name(name)
    name = tostring(name or "")
    if not name:match("^[%w_][%w_%-]*$") then
        return nil, "invalid helper name (use letters, digits, _ or -)"
    end
    return name
end

function M:_helper_paths(name, scope)
    local ok, err = self:_helper_name(name)
    if not ok then return nil, err end
    local root, rerr = self:_helper_root(scope)
    if not root then return nil, rerr end
    local dir = root.dir
    return {
        name = name,
        scope = root.scope,
        dir = dir,
        src = dir .. "/" .. name .. ".c",
        lua = dir .. "/" .. name .. ".lua",
        tool = dir .. "/" .. name .. ".tool.json",
        manifest = dir .. "/" .. name .. ".json",
        so = dir .. "/" .. name .. ".so",
    }
end

local function unique_so(path)
    local base = path:gsub("%.so$", "")
    local stamp = os.time()
    local candidate = string.format("%s-%d.so", base, stamp)
    local n = 0
    while file_size(candidate) do
        n = n + 1
        candidate = string.format("%s-%d-%d.so", base, stamp, n)
    end
    return candidate
end

function M:_helper_so_abs(name)
    local ok, err = self:_helper_name(name)
    if not ok then return nil, err end
    for _, root in ipairs(self:_helper_roots()) do
        local so_path
        local f = io.open(root.dir .. "/" .. name .. ".json", "rb")
        if f then
            local raw = f:read("*a")
            f:close()
            local ok, manifest = pcall(cjson.decode, raw or "")
            if ok and type(manifest) == "table" and type(manifest.so) == "string" then
                local rel = manifest.so:gsub("^helper/", "")
                if rel:sub(1, 1) ~= "/" and not rel:find("%.%.") then
                    so_path = root.dir .. "/" .. rel
                end
            end
        end
        if not so_path then so_path = root.dir .. "/" .. name .. ".so" end
        if file_size(so_path) then return so_path end
    end
    return nil, "helper not built (run native action=build first)"
end

function M:_helper_find(name, need_lua)
    for _, root in ipairs(self:_helper_roots()) do
        local paths = self:_helper_paths(name, root.scope)
        if paths then
            if need_lua then
                -- schema 可以内嵌在 .lua 里，.tool.json 变成可选
                if file_size(paths.lua) then return paths end
            elseif file_size(paths.src) or file_size(paths.manifest) then
                return paths
            end
        end
    end
    return nil
end

function M:native_build(name, code, lang, libs, scope)
    local p, err = self:_helper_paths(name, scope)
    if not p then return "error: " .. err end
    code = tostring(code or "")
    if code == "" then return "error: code is required" end
    lang = (lang == "c++" or lang == "cpp" or lang == "cxx") and "c++" or "c"

    local src = p.src
    if lang == "c++" then src = src:gsub("%.c$", ".cpp") end
    local ok, werr = write_abs(src, code)
    if not ok then return "error: " .. tostring(werr) end

    local so_abs = unique_so(p.so)
    local cc = lang == "c++" and "c++" or "cc"
    local parts = { cc, "-shared", "-fPIC", "-O2", "-Wall", "-Wextra" }
    if lang == "c++" then parts[#parts + 1] = "-std=c++17" end
    parts[#parts + 1] = "-o"
    parts[#parts + 1] = shq(so_abs)
    parts[#parts + 1] = shq(src)
    if type(libs) == "string" then libs = { libs } end
    for _, lib in ipairs(libs or {}) do
        lib = tostring(lib)
        if lib:match("^[%w_%+%-%.]+$") then
            parts[#parts + 1] = "-l" .. lib
        end
    end

    local out = self:bash(table.concat(parts, " "))
    if not file_size(so_abs) then
        return "error: helper build failed\n" .. tostring(out)
    end

    local manifest = {
        name = p.name,
        scope = p.scope,
        lang = lang,
        source = src:match("[^/]+$"),
        so = so_abs:match("[^/]+$"),
        built_at = os.time(),
        abi = NATIVE_ABI,
    }
    local mok, merr = write_abs(p.manifest, cjson.encode(manifest))
    if not mok then return "error: " .. tostring(merr) end

    local cleanup = io.popen("ls -1 " .. shq(p.dir) .. " 2>/dev/null")
    if cleanup then
        local pattern = "^" .. p.name:gsub("%-", "%%-") .. "%-.*%.so$"
        for line in cleanup:lines() do
            if line:match(pattern) then
                local old = p.dir .. "/" .. line
                if old ~= so_abs then os.remove(old) end
            end
        end
        cleanup:close()
    end

    return "built native helper " .. p.name .. " (" .. p.scope .. ") -> " ..
        so_abs:match("[^/]+$") ..
        "\nABI: " .. NATIVE_ABI ..
        "\nCall: native(action=\"run\", name=\"" .. p.name .. "\", input=\"...\")"
end

function M:native_run(name, input)
    local so_abs, serr = self:_helper_so_abs(name)
    if not so_abs then return "error: " .. tostring(serr) end

    local ffi = require("ffi")
    pcall(ffi.cdef, [[
        char *lite_helper(const char *input);
        void lite_helper_free(char *out);
    ]])
    local ok, lib = pcall(ffi.load, so_abs)
    if not ok then return "error: ffi.load failed: " .. tostring(lib) end
    local okf, fn = pcall(function() return lib.lite_helper end)
    if not okf or fn == nil then return "error: helper does not export lite_helper" end

    local arg
    if type(input) == "table" then
        arg = cjson.encode(input)
    elseif input == nil then
        arg = "{}"
    else
        arg = tostring(input)
    end

    local out = fn(arg)
    if out == nil then return "(helper returned NULL)" end
    local s = ffi.string(out)
    local free_ok, free = pcall(function() return lib.lite_helper_free end)
    if free_ok and free ~= nil then pcall(free, out) end
    if s == "" then return "(empty output)" end
    return truncate(s)
end

function M:native_list()
    local roots = self:_helper_roots()
    local lines = {}
    for _, root in ipairs(roots) do
        local p = io.popen("ls -1 " .. shq(root.dir) .. " 2>/dev/null")
        if p then
            for line in p:lines() do
                if line:sub(1, 1) ~= "." then
                    lines[#lines + 1] = string.format("[%s] %s", root.scope, line)
                end
            end
            p:close()
        end
    end
    if #lines == 0 then return "(no native helpers)" end
    return table.concat(lines, "\n")
end

-- helper lua 文件返回 { schema = {...}, run = function(args, env) } 即可内嵌声明。
-- 老写法（<name>.tool.json + <name>.lua）继续可用；两者同时存在时 .tool.json 优先。
-- 同一个文件也可以只声明 hooks（见 HOOK_KINDS），此时它是一个插件而不是工具。
local HOOK_KINDS = { "before_tool", "after_tool", "on_user_turn", "on_compact", "on_session_end" }

local function helper_lua_load(path)
    local chunk, lerr = loadfile(path)
    if not chunk then return nil, "load failed: " .. tostring(lerr) end
    local ok, mod = pcall(chunk)
    if not ok then return nil, "load failed: " .. tostring(mod) end
    return mod
end

local function helper_lua_schema(name, mod)
    if type(mod) ~= "table" then return nil, "must return { run = function(args, env) }" end
    if type(mod.run) ~= "function" then
        if type(mod.hooks) == "table" then return nil end
        return nil, "must return { run = function(args, env) }"
    end
    local schema = mod.schema
    if type(schema) ~= "table" or type(schema.parameters) ~= "table" then return nil end
    if schema.name ~= nil and schema.name ~= name then
        return nil, "schema.name does not match file name"
    end
    return schema
end

-- 扫描一次就是一次 ls fork。原来每轮 schemas() 都扫，既是白烧 fork，也让运行中
-- 新建的 helper 悄悄挤进工具列表 —— schema 一变前缀缓存全废。这里固定成会话快照，
-- 运行时试验请用 lua 工具（进程外 -e），改 helper 后重启生效。
function M:_scan_helper_schemas()
    local seen = {}
    local out = {}
    local errors = {}
    local plugins = {}
    local meta = {}
    local function push(name, schema, origin)
        seen[name] = true
        out[#out + 1] = {
            type = "function",
            ["function"] = {
                name = name,
                description = schema.description or "",
                parameters = schema.parameters,
            },
        }
        if origin then
            meta[name] = {
                name = name, path = origin.path, scope = origin.scope,
                tool = true, hooks = {},
            }
        end
    end
    for _, root in ipairs(self:_helper_roots()) do
        local listed = io.popen("ls -1 " .. shq(root.dir) .. " 2>/dev/null")
        if listed then
            local entries = {}
            for line in listed:lines() do entries[#entries + 1] = line end
            listed:close()

            local by_name = {}
            local order = {}
            for _, line in ipairs(entries) do
                local name = line:match("^([%w_][%w_%-]*)%.tool%.json$")
                if name and not BUILTIN_TOOLS[name] and not seen[name] then
                    local raw = read_file(root.dir .. "/" .. line)
                    local ok, schema = pcall(cjson.decode, raw or "")
                    if ok and type(schema) == "table"
                        and (schema.name == nil or schema.name == name)
                        and type(schema.parameters) == "table" then
                        push(name, schema, { path = root.dir .. "/" .. line, scope = root.scope })
                    end
                end
                local bare = line:match("^([%w_][%w_%-]*)%.lua$")
                if bare and not by_name[bare] then
                    by_name[bare] = true
                    order[#order + 1] = bare
                end
            end
            table.sort(order)

            for _, bare in ipairs(order) do
                if not BUILTIN_TOOLS[bare] then
                    local lua_path = root.dir .. "/" .. bare .. ".lua"
                    if file_size(lua_path) then
                        local mod, lerr = helper_lua_load(lua_path)
                        if not mod then
                            if not seen[bare] then errors[bare] = lerr end
                        else
                            if type(mod) == "table" and type(mod.hooks) == "table" then
                                plugins[#plugins + 1] = {
                                    name = bare, path = lua_path, dir = root.dir,
                                    scope = root.scope, mod = mod,
                                }
                            end
                            -- 工具列表里同名只留一个：.tool.json 优先于内嵌 schema。
                            if not seen[bare] then
                                local schema, serr = helper_lua_schema(bare, mod)
                                if schema then
                                    push(bare, schema, { path = lua_path, scope = root.scope })
                                elseif serr then
                                    errors[bare] = serr
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    self._helper_errors = errors
    self._helper_plugins = self.plugins and plugins or {}
    local kinds = {}
    for _, p in ipairs(self._helper_plugins) do
        for _, k in ipairs(HOOK_KINDS) do
            if type(p.mod.hooks[k]) == "function" then kinds[k] = true end
        end
    end
    self._hook_kinds = kinds
    for _, p in ipairs(self._helper_plugins) do
        local row = meta[p.name]
        if not row then
            row = { name = p.name, path = p.path, scope = p.scope, tool = false }
            meta[p.name] = row
        end
        row.hooks = {}
        for _, k in ipairs(HOOK_KINDS) do
            if type(p.mod.hooks[k]) == "function" then row.hooks[#row.hooks + 1] = k end
        end
    end
    self._helper_meta = meta
    return out
end

function M:_helper_schemas()
    if not self._helper_cache then
        self._helper_cache = self:_scan_helper_schemas()
    end
    return self._helper_cache
end

-- 插件清单：helper 是隐式加载的，坏了没人看得见（`_helper_errors` 以前只存不展示）。
-- 只读快照，不做任何加载；`lite plugins` 和 TUI 启动都走这里。
function M:plugin_report()
    if self.plugins then self:_helper_schemas() end
    local entries = {}
    for _, row in pairs(self._helper_meta or {}) do entries[#entries + 1] = row end
    table.sort(entries, function(a, b) return a.name < b.name end)

    local errors = {}
    for name, err in pairs(self._helper_errors or {}) do
        errors[#errors + 1] = { name = name, error = tostring(err) }
    end
    table.sort(errors, function(a, b) return a.name < b.name end)

    local roots = {}
    if self.plugins then roots = self:_helper_roots() end

    local rep = {
        enabled = self.plugins and true or false,
        entries = entries,
        errors = errors,
        roots = roots,
        tool_count = 0,
        hook_count = 0,
    }
    for _, row in ipairs(entries) do
        if row.tool then rep.tool_count = rep.tool_count + 1 end
        if #row.hooks > 0 then rep.hook_count = rep.hook_count + 1 end
    end
    return rep
end

-- 人读版本，给 `lite plugins` 和 TUI 提示用。
function M:plugins_report()
    local rep = self:plugin_report()
    local lines = {}
    if not rep.enabled then
        lines[#lines + 1] = "plugins: disabled (--no-plugins / LITE_PLUGINS=0)"
        return table.concat(lines, "\n")
    end
    lines[#lines + 1] = string.format(
        "plugins: %d helper tool(s), %d hook plugin(s), %d error(s)",
        rep.tool_count, rep.hook_count, #rep.errors)
    for _, root in ipairs(rep.roots) do
        lines[#lines + 1] = string.format("root[%s]: %s", tostring(root.scope), tostring(root.dir))
    end
    if #rep.entries == 0 then
        lines[#lines + 1] = "  (no helper plugins)"
    end
    for _, row in ipairs(rep.entries) do
        local kinds = {}
        if row.tool then kinds[#kinds + 1] = "tool" end
        if #row.hooks > 0 then kinds[#kinds + 1] = "hooks=" .. table.concat(row.hooks, ",") end
        lines[#lines + 1] = string.format("  %-20s %-28s %s",
            row.name, table.concat(kinds, " "), tostring(row.path or ""))
    end
    for _, err in ipairs(rep.errors) do
        lines[#lines + 1] = string.format("  error %s: %s", err.name, err.error)
    end
    return table.concat(lines, "\n")
end

-- 插件 hook。全部走会话快照（`self._helper_plugins`）：hook 列表同样不能在运行中
-- 变长 —— 中途改插件语义比改工具 schema 更难查，改完重启。
--
-- 约定：
--   before_tool(name, args, env)  返回字符串 = 拦截，该串作为工具结果给模型，
--                                 工具不执行；返回 false = 拦截（默认文案）。
--   after_tool(name, args, result, env)  返回字符串 = 替换结果；nil 保持原样。
--   on_user_turn(text, env)       返回字符串 = 替换本轮 user 文本。
--   on_compact(info, env)         压缩成功后回调，返回值忽略。
--   on_session_end(env)           一次 run 收口时回调一次，返回值忽略。
--
-- 错误一律 fail-open：hook 抛错 → 记进 `self._hook_errors`，按放行/原样处理。
-- 插件是附加逻辑，不是执行路径；写错一个 hook 不能把 agent 卡死。

function M:_hook_error(p, kind, err)
    self._hook_errors = self._hook_errors or {}
    self._hook_errors[#self._hook_errors + 1] =
        tostring(p.name) .. "." .. kind .. ": " .. tostring(err)
end

-- 钩子也进追踪账本：插件 hook 慢/抛错是「某个功能莫名变慢」的常见暗坑，
-- 而且它和工具在同一个 execute 里，不单独记就会被算到 tool 头上。
function M:_hook_invoke(p, kind, fn, ...)
    if not prof then return pcall(fn, ...) end
    local t0 = prof.now_ms()
    local ok, res = pcall(fn, ...)
    prof.record("hook:" .. kind, prof.now_ms() - t0, ok)
    if not ok then prof.count("hook.errors") end
    return ok, res
end

function M:has_hooks(kind)
    self:_helper_schemas()
    local kinds = self._hook_kinds
    if not kinds then return false end
    if kind == nil then return next(kinds) ~= nil end
    return kinds[kind] == true
end

function M:before_tool(name, args, env)
    if not self:has_hooks("before_tool") then return nil end
    for _, p in ipairs(self._helper_plugins) do
        local fn = p.mod.hooks.before_tool
        if type(fn) == "function" then
            local ok, res = self:_hook_invoke(p, "before_tool", fn, name, args, env or self:_helper_env(p))
            if not ok then
                self:_hook_error(p, "before_tool", res)
            elseif type(res) == "string" and res ~= "" then
                return "blocked by hook " .. p.name .. ": " .. res
            elseif res == false then
                return "blocked by hook " .. p.name
            end
        end
    end
    return nil
end

function M:after_tool(name, args, result, env)
    if not self:has_hooks("after_tool") then return result end
    for _, p in ipairs(self._helper_plugins) do
        local fn = p.mod.hooks.after_tool
        if type(fn) == "function" then
            local ok, res = self:_hook_invoke(p, "after_tool", fn, name, args, result, env or self:_helper_env(p))
            if not ok then
                self:_hook_error(p, "after_tool", res)
            elseif type(res) == "string" then
                result = res
            end
        end
    end
    return result
end

function M:on_user_turn(text, env)
    if not self:has_hooks("on_user_turn") then return text end
    for _, p in ipairs(self._helper_plugins) do
        local fn = p.mod.hooks.on_user_turn
        if type(fn) == "function" then
            local ok, res = self:_hook_invoke(p, "on_user_turn", fn, text, env or self:_helper_env(p))
            if not ok then
                self:_hook_error(p, "on_user_turn", res)
            elseif type(res) == "string" and res ~= "" then
                text = res
            end
        end
    end
    return text
end

function M:on_compact(info, env)
    if not self:has_hooks("on_compact") then return end
    for _, p in ipairs(self._helper_plugins) do
        local fn = p.mod.hooks.on_compact
        if type(fn) == "function" then
            local ok, err = self:_hook_invoke(p, "on_compact", fn, info or {}, env or self:_helper_env(p))
            if not ok then self:_hook_error(p, "on_compact", err) end
        end
    end
end

function M:on_session_end(env)
    if not self:has_hooks("on_session_end") then return end
    for _, p in ipairs(self._helper_plugins) do
        local fn = p.mod.hooks.on_session_end
        if type(fn) == "function" then
            local ok, err = self:_hook_invoke(p, "on_session_end", fn, env or self:_helper_env(p))
            if not ok then self:_hook_error(p, "on_session_end", err) end
        end
    end
end

-- helper/插件共用的 env：插件与工具同进程同权限，能拿到的就这些。
function M:_helper_env(p)
    local ffi = require("ffi")
    return {
        cwd = normalize(self.cwd):gsub("/+$", ""),
        helper_dir = p.dir or "",
        scope = p.scope,
        -- [埋点] usage 读侧入口：插件（如 helper/tokens.lua）经 env.memory 读每日账本。
        memory = self.memory,   -- 插件读会话/每日账本用（只读用 get/usage_day）
        -- 读配置里的密钥/环境量：进程环境优先，缺失回退 .env（不 setenv，key 不进
        -- environ）。插件想读 DEEPSEEK_API_KEY 之类一律用 env.getenv，别直接 os.getenv。
        getenv = function(k)
            local ok, cfgmod = pcall(require, "core.config")
            if ok and cfgmod and cfgmod.env then return cfgmod.env(k) end
            return os.getenv(k)
        end,
        ffi = ffi,
        load = function(n)
            local so, serr = self:_helper_so_abs(n)
            if not so then error(serr) end
            return ffi.load(so)
        end,
        call = function(n, input)
            return self:native_run(n, input)
        end,
    }
end

function M:_run_helper_tool(name, args)
    if BUILTIN_TOOLS[name] then return nil end
    local p = self:_helper_find(name, true)
    if not p then return nil end

    local chunk, lerr = loadfile(p.lua)
    if not chunk then
        return "error: helper lua load failed: " .. tostring(lerr)
    end
    local ok, mod = pcall(chunk)
    if not ok or type(mod) ~= "table" or type(mod.run) ~= "function" then
        return "error: helper lua must return { run = function(args, env) }"
    end

    local env = self:_helper_env(p)
    local ok2, res = pcall(mod.run, args or {}, env)
    if not ok2 then
        return "error: helper " .. name .. ": " .. tostring(res)
    end
    if res == nil then return "(helper returned nil)" end
    return truncate(tostring(res))
end

function M:native_wrap(name, lua_code, description, parameters, scope)
    local p, err = self:_helper_paths(name, scope)
    if not p then return "error: " .. err end
    if BUILTIN_TOOLS[name] then return "error: cannot override built-in tool " .. name end
    lua_code = tostring(lua_code or "")
    if lua_code == "" then return "error: lua code is required" end
    if type(parameters) ~= "table" then
        return "error: parameters must be a JSON schema object"
    end
    local ok, werr = write_abs(p.lua, lua_code)
    if not ok then return "error: " .. tostring(werr) end
    local schema = {
        name = name,
        description = tostring(description or ("native helper " .. name)),
        parameters = parameters,
    }
    local ok2, werr2 = write_abs(p.tool, cjson.encode(schema))
    if not ok2 then return "error: " .. tostring(werr2) end
    return "installed helper tool " .. name .. " (" .. p.scope .. ")" ..
        "; call it as " .. name .. "(...)"
end

function M:native_remove(name, scope)
    local p, err = self:_helper_paths(name, scope)
    if not p then return "error: " .. err end
    for _, path in ipairs({
        p.lua, p.tool, p.manifest, p.so, p.src,
        p.src:gsub("%.c$", ".cpp"),
    }) do
        os.remove(path)
    end
    local listing = io.popen("ls -1 " .. shq(p.dir) .. " 2>/dev/null")
    if listing then
        local pattern = "^" .. p.name:gsub("%-", "%%-") .. "%-.*%.so$"
        for line in listing:lines() do
            if line:match(pattern) then os.remove(p.dir .. "/" .. line) end
        end
        listing:close()
    end
    return "removed helper " .. name .. " (" .. p.scope .. ")"
end

function M:native(action, name, code, lang, libs, input, lua_code, description, parameters, scope)
    if action == "build" then
        return self:native_build(name, code, lang, libs, scope)
    elseif action == "run" then
        return self:native_run(name, input)
    elseif action == "wrap" then
        return self:native_wrap(name, lua_code, description, parameters, scope)
    elseif action == "remove" then
        return self:native_remove(name, scope)
    elseif action == "list" then
        return self:native_list()
    end
    return "error: action must be build, run, wrap, remove, or list"
end

-- lua 工具：进程外跑一段 LuaJIT（tools/lua.sh -e），参数以 JSON 走环境变量。
-- 刻意不做进程内 loadstring：死循环会卡住 agent，崩溃会带崩主进程。
local LUA_TOOL_ADAPTER = [=[
local okj, cjson = pcall(require, "cjson")
if not okj then io.write("error: cjson unavailable") os.exit(0) end
local raw = os.getenv("LITE_LUA_ARGS") or "{}"
local okd, req = pcall(cjson.decode, raw)
if not okd or type(req) ~= "table" then
  io.write("error: bad args: " .. tostring(req)) os.exit(0)
end
args = req.input
local chunk, err = loadstring(req.code or "", "=lua")
if not chunk then io.write("error: " .. tostring(err)) os.exit(0) end
local ok, res = pcall(chunk)
if not ok then io.write("error: " .. tostring(res)) os.exit(0) end
if type(res) == "table" then
  local okj2, j = pcall(cjson.encode, res)
  if okj2 then res = j end
end
if res ~= nil then io.write(tostring(res)) end
os.exit(0)
]=]

local function lua_plugin_bin(cwd)
    local cands = {}
    local root = lite_root_dir()
    if root then cands[#cands + 1] = root .. "/tools/lua.sh" end
    cands[#cands + 1] = (normalize(cwd or "."):gsub("/+$", "")) .. "/tools/lua.sh"
    for _, p in ipairs(cands) do
        local f = io.open(p, "r")
        if f then
            f:close()
            return p
        end
    end
    return nil
end

function M:lua(args)
    args = args or {}
    local code = tostring(args.code or "")
    if code == "" then return "error: code is required" end
    local bin = lua_plugin_bin(self.cwd)
    if not bin then return "error: tools/lua.sh not found (set LITE_ROOT)" end
    local req = { code = code }
    if args.input ~= nil then req.input = args.input end
    local ok, payload = pcall(cjson.encode, req)
    if not ok then return "error: cannot encode input: " .. tostring(payload) end
    local timeout = math.floor(tonumber(args.timeout) or 30)
    if timeout < 1 then timeout = 1 end
    if timeout > 120 then timeout = 120 end
    -- tools/lua.sh 会 cd 到 LITE_CWD：插件脚本按相对路径找模块/数据文件，
    -- 而不是跟着 agent 进程的 cwd（TUI 里通常是仓库根）跑。
    local root = self.real_root or self.cwd or "."
    local cmd = "LITE_CWD=" .. shq(root) .. " timeout " .. tostring(timeout)
        .. " env LITE_LUA_ARGS=" .. shq(payload)
        .. " " .. shq(bin) .. " -e " .. shq(LUA_TOOL_ADAPTER)
    -- LuaJIT 的 popen:close() 只返回 true，拿不到退出码，所以让 shell 回显 rc。
    local proc = io.popen("sh -c " .. shq(cmd .. '; echo "__lite_rc=$?"') .. " 2>&1")
    if not proc then return "error: cannot spawn " .. tostring(bin) end
    local out = proc:read("*a") or ""
    proc:close()
    local rc = tonumber(out:match("__lite_rc=(%d+)%s*$"))
    out = out:gsub("%s*__lite_rc=%d+%s*$", "")
    if rc == 124 then
        return "error: timeout after " .. tostring(timeout) .. "s"
    end
    return truncate(out)
end

-- append=true 追加写：长文件分多次落盘（第一次 write，之后 append），
-- 避免单次输出被 max_tokens 截断时整段内容白写。
function M:write(path, content, append)
    local abs, err = self:resolve(path)
    if not abs then return "error: " .. err end
    local dir = abs:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then os.execute("mkdir -p " .. shq(dir)) end
    local mode, how = "wb", "wrote"
    if append then
        mode, how = "ab", "appended"
    end
    local f, oerr = io.open(abs, mode)
    if not f then return "error: " .. tostring(oerr) end
    f:write(content or "")
    f:close()
    return string.format("%s %d bytes to %s", how, #(content or ""), abs)
end

-- old 里只有 \n、文件是 CRLF 时字面 find 必失败（needle 中间缺 \r）。
-- 只在整段失配后按变形重试一次；缩进/tab 一律不猜，那属于调用方要把 old 写准。
local function crlf_variant(old)
    if not old:find("\n", 1, true) then return nil end
    local v = old:gsub("\r\n", "\n"):gsub("\n", "\r\n")
    if v ~= old then return v end
    return nil
end

-- 失配时给一条能落地的线索：拿 old 首个非空行做字面子串扫，报「最近在第 N 行」。
-- 只报位置不做模糊替换——自动挑一处「差不多」的地方改，比报错危险得多。
local function nearest_line(s, old)
    local needle
    for line in (old .. "\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", "")
        if line:find("%S") then needle = line:match("^[ \t]*(.-)[ \t]*$"); break end
    end
    if not needle or needle == "" then return nil end
    local n, from = 0, 1
    while true do
        local nl = s:find("\n", from, true)
        local line = s:sub(from, (nl or #s + 1) - 1)
        n = n + 1
        if line:find(needle, 1, true) then
            return string.format("nearest line %d: %s", n, (line:gsub("^%s+", ""):sub(1, 80)))
        end
        if not nl then return nil end
        from = nl + 1
    end
end

-- 同目录 tmp + rename：旧实现 wb 直覆，进程被杀/磁盘满就地把文件截断成半截。
-- chmod --reference 沿用原 mode，否则 0755 的脚本被编辑一次就悄悄降成 0644。
local function write_atomic(abs, content)
    local tmp = abs .. ".lite-tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return nil, err end
    local ok = f:write(content)
    f:close()
    if not ok then os.remove(tmp); return nil, "write failed" end
    os.execute("chmod --reference=" .. shq(abs) .. " " .. shq(tmp) .. " 2>/dev/null")
    local rok, rerr = os.rename(tmp, abs)
    if not rok then os.remove(tmp); return nil, "rename failed: " .. tostring(rerr) end
    return true
end

function M:edit(path, old, new)
    local abs, err = self:resolve(path)
    if not abs then return "error: " .. err end
    if old == nil or old == "" then return "error: empty old text" end
    -- new 必须是显式字符串。缺字段曾被当成 ""，一次参数名写错就把整块静默删掉。
    if new == nil then
        return "error: missing `new` (pass new=\"\" on purpose to delete the matched text)"
    end
    local s, rerr = read_file(abs)
    if not s then return "error: " .. rerr end

    local needle, i = old, s:find(old, 1, true)
    local note = ""
    if not i then
        local crlf = crlf_variant(old)
        if crlf then
            i = s:find(crlf, 1, true)
            if i then needle, note = crlf, " (matched CRLF)" end
        end
    end
    if not i then
        local near = nearest_line(s, old)
        return "error: old text not found in " .. abs
            .. (near and (" (" .. near .. ")") or "")
    end

    -- CRLF 命中时 new 也补成 CRLF，否则一份文件被编辑几次就成混行尾（git diff 全长红）。
    if note ~= "" then new = new:gsub("\r\n", "\n"):gsub("\n", "\r\n") end

    local before = s
    s = before:sub(1, i - 1) .. new .. before:sub(i + #needle)
    local wok, werr = write_atomic(abs, s)
    if not wok then return "error: " .. tostring(werr) end

    local root = normalize(self.cwd):gsub("/+$", "")
    local diff = make_edit_diff(root, abs, before, i, needle, new)
    return "edited " .. abs .. note .. "\n" .. diff
end

-- 工具失败时把「原发参数」和「schema 必填项」一起回传，模型照着补就行，不用猜。
function M:tool_spec(name)
    local map = self._schema_map
    if not map then
        map = {}
        local ok, list = pcall(function() return self:schemas() end)
        if ok and type(list) == "table" then
            for _, s in ipairs(list) do
                local fn = s["function"]
                if fn and fn.name then map[fn.name] = fn.parameters or {} end
            end
        end
        self._schema_map = map
    end
    return map[name]
end

function M:required_args(name)
    local p = self:tool_spec(name)
    local list = {}
    for _, k in ipairs((p and p.required) or {}) do list[#list + 1] = tostring(k) end
    return list
end

function M:error_hint(name, args, out)
    if type(out) ~= "string" or not out:match("^error") then return out end
    local p = self:tool_spec(name)
    if not p then return out end
    local keys = {}
    for k in pairs(p.properties or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    local sent = {}
    for _, k in ipairs(keys) do
        local v = args and args[k]
        if v ~= nil then
            local s = tostring(v):gsub("%s+", " ")
            if #s > 40 then s = s:sub(1, 40) .. "..." end
            sent[#sent + 1] = k .. "=" .. s
        end
    end
    local req = self:required_args(name)
    local parts = {}
    if #sent > 0 then parts[#parts + 1] = "args sent: " .. table.concat(sent, ", ") end
    if #req > 0 then parts[#parts + 1] = "required: " .. table.concat(req, ", ") end
    if #parts == 0 then return out end
    return out .. "\n[tool " .. name .. "] " .. table.concat(parts, " | ")
end

function M:execute(name, args)
    args = args or {}
    local p_t0 = prof and prof.now_ms()
    local ok, out = pcall(function()
        if name == "bash" then
            return self:bash(args.command or "", args)
        elseif name == "wait" then
            return self:wait(args)
        elseif name == "web" then
            return self:web(args.url, args.max_chars)
        elseif name == "lua" then
            return self:lua(args)
        elseif name == "read" then
            if type(args.paths) == "table" then
                return self:read_many(args.paths, args.offset, args.limit)
            end
            if args.path == nil then return "error: read needs path or paths" end
            return self:read(args.path, args.offset, args.limit)
        elseif name == "ocr" then
            return self:ocr(args.path, args.boxes, args.layout)
        elseif name == "resize" then
            return self:resize(args.path, args.width, args.height, args.output, args.force)
        elseif name == "native" then
            return self:native(args.action, args.name, args.code, args.lang, args.libs,
                args.input, args.lua, args.description, args.parameters, args.scope)
        elseif name == "write" then
            return self:write(args.path, args.content or "", args.append)
        elseif name == "edit" then
            return self:edit(args.path, args.old, args.new)
        elseif name == "remember" then
            if not self.memory then return "error: memory disabled" end
            local ok, rerr = self.memory:remember_fact(args.key, args.content, args.tags)
            if not ok then
                return "error: remember failed: " .. tostring(rerr or "unknown reason")
            end
            -- 同一句话顺手灌进共享库（memdb/）：私有 mem.bin 是本机脑，memdb 是公共告示板。
            -- 写失败只提示、不报错——共享盘没挂不该让记忆功能整体失败。
            local shared, serr = Memdb.append({
                key = args.key, text = args.content, tags = args.tags,
                cwd = self.ctx and self.ctx.session and self.ctx.session.cwd,
            })
            if not shared then
                return string.format("remembered %s (shared db unavailable: %s)",
                    tostring(args.key), tostring(serr or "unknown"))
            end
            return "remembered " .. tostring(args.key) .. " (local + shared)"
        elseif name == "recall" then
            if not self.memory then return "error: memory disabled" end
            -- 显式 recall 才允许翻原始 transcript，并带上当前会话 id（否则跨会话扫）。
            local sid = self.ctx and self.ctx.session and self.ctx.session.id
            -- 工具返回同样受预算约束：自动注入走 memory_block（400 字/条、2400 总），
            -- 显式 recall 早先无上限，5 条 turn 就能吐 7KB 进上下文。
            local item_chars = tonumber(args.item_chars) or 900
            local total_chars = tonumber(args.max_chars) or 4000
            local items = self.memory:recall(args.query, args.limit or 5,
                { session_id = sid, transcript = args.transcript == true,
                  item_chars = item_chars,
                  kind = args.kind,
                  cwd = self.ctx and self.ctx.session and self.ctx.session.cwd })
            -- 共享库（其他 agent 写的）单独算，排在本地结果后面：本地是本机亲眼所见，
            -- 可信度天然更高。共享库的冗余、过期、互相矛盾是常态，读的人自己筛。
            local shared, scanned = Memdb.search(args.query, 3)
            local mine = {}
            for _, it in ipairs(items) do mine[(it.text or ""):gsub("%s+", " "):lower()] = true end
            for _, r in ipairs(shared) do
                -- 自己刚写进去的那份：本地已经有了，别再占一行上下文
                if not mine[(r.text or ""):gsub("%s+", " "):lower()] then
                    items[#items + 1] = {
                        key = "shared@" .. tostring(r.origin or "?"),
                        text = string.format("%s: %s", tostring(r.key), tostring(r.text)),
                    }
                end
            end
            if #items == 0 then
                if scanned and scanned > 0 then
                    return string.format("no memory matched (%d shared entries scanned)", scanned)
                end
                return "no memory found"
            end
            local out, used = {}, 0
            for _, it in ipairs(items) do
                local line = string.format("[%s] %s", it.key, it.text)
                if used + #line + 1 > total_chars then
                    out[#out + 1] = string.format("…（还有 %d 条未展开：缩小 query 或调大 max_chars）",
                        #items - #out)
                    break
                end
                out[#out + 1] = line
                used = used + #line + 1
            end
            return table.concat(out, "\n")
        elseif name == "history" then
            if not self.memory then return "error: memory disabled" end
            local sid = args.session_id
                or (self.ctx and self.ctx.session and self.ctx.session.id)
            if not sid then return "error: no session id" end
            local rows, meta = self.memory:history(sid, {
                limit = tonumber(args.limit), offset = tonumber(args.offset),
                role = args.role, item_chars = tonumber(args.item_chars),
                max_chars = tonumber(args.max_chars),
            })
            if #rows == 0 then
                return string.format("no history in session %s (last msg #%s)",
                    tostring(sid), tostring(meta.last or 0))
            end
            local out = { string.format("session %s · msg #%s..#%s / %s%s%s",
                tostring(sid), tostring(meta.from), tostring(meta.to), tostring(meta.last),
                (tonumber(meta.dropped) or 0) > 0
                    and string.format(" · 更早 %d 条被 max_chars 丢掉（调大或加 offset）", meta.dropped)
                    or "",
                args.role and (" · role=" .. tostring(args.role)) or "") }
            for _, r in ipairs(rows) do
                local c = tostring(r.content or "")
                if type(r.tool_calls) == "table" then
                    local names = {}
                    for _, tc in ipairs(r.tool_calls) do
                        names[#names + 1] = tostring(tc["function"] and tc["function"].name or "?")
                    end
                    c = (c ~= "" and (c .. " ") or "") .. "→" .. table.concat(names, ",")
                end
                if r.truncated then
                    c = c .. string.format("…(+%d 字)", r.truncated.chars - r.truncated.shown)
                end
                out[#out + 1] = string.format("#%s %s %s: %s", tostring(r.seq),
                    r.ts and os.date("%m-%d %H:%M", r.ts) or "--", tostring(r.role), c)
            end
            return table.concat(out, "\n")
        elseif name == "todo" then
            if not self.todos then return "error: todo disabled" end
            return self.todos:set(args.items)
        elseif name == "compact" then
            local agent = self.agent
            if not agent or not agent.compact_now then
                return "error: compaction unavailable (no agent attached)"
            end
            local ok, st = agent:compact_now({
                keep_turns = args.keep_turns, note = args.note,
            })
            if not ok then
                return "not compacted: " .. tostring(st and st.reason or "unknown reason")
                    .. ". The window is unchanged; keep working, the automatic trigger still applies."
            end
            local s = (st and st.stats) or {}
            local out = string.format(
                "folded %d chars of transcript into a %d-char briefing (%d messages, kept %d user turn(s) verbatim, %d clipped)",
                tonumber(s.before_chars) or 0, tonumber(s.digest_chars) or 0,
                tonumber(st and st.messages) or 0, tonumber(s.kept_user) or 0,
                tonumber(s.clipped) or 0)
            if tonumber(s.dropped_user) and s.dropped_user > 0 then
                out = out .. string.format("; %d long user message(s) went into the briefing", s.dropped_user)
            end
            return out .. ". Session messages and memory are untouched — recall/history still see the original text."
        elseif name == "reboot" then
            if not self.ctx or not self.ctx.settings then return "error: no ctx" end
            self.ctx.settings.reboot = true
            -- 可选的「重启后自动发的那句」；空/非字符串 = 用默认提示词。
            local prompt = ""
            if type(args.prompt) == "string" then
                prompt = args.prompt:gsub("^%s+", ""):gsub("%s+$", "")
            end
            self.ctx.settings.reboot_prompt = prompt ~= "" and prompt or nil
            local first = prompt ~= "" and string.format("之后自动发出你给的这句：%q", prompt)
                or "之后自动发出 \"重启成功，继续工作。\""
            return "reboot requested: lite will restart as a fresh process with --reboot after "
                .. "this turn and " .. first .. ". New helper plugins and "
                .. "rebuilt .so files will be in the tool list then."
        elseif name == "shutdown" then
            if not self.ctx or not self.ctx.settings then return "error: no ctx" end
            self.ctx.settings.exit = true
            return "shutdown requested: lite will exit after this turn. Session, memory "
                .. "and todo stay on disk; no auto-resume (unlike reboot)."
        elseif name == "modes" then
            -- 关模式的落点在 TUI（状态全在 loop.lua 的闭包里）。core 不认识 tui，
            -- 所以走 ctx.settings 上注册的回调 —— 和 settings.exit / settings.reboot
            -- 同一条路子：core 置意图，tui 消费。
            local Modes = require("core.modes")
            local names, err = Modes.parse(args.mode)
            if not names then return "error: " .. err end
            local settings = self.ctx and self.ctx.settings or nil
            -- 只有一个语义：关模式。曾经还有一条「报判定」（result/note），那是监工要的；
            -- 监工删了就没人读判定，留着这参数只会让模型对着空气报结论。
            local fn = settings and settings.on_mode_off
            if type(fn) ~= "function" then
                return "no TUI attached (" .. tostring(Modes.describe(names))
                    .. "): these modes only exist in the interactive TUI, nothing to turn off here"
            end
            local ok, res = pcall(fn, names)
            if not ok then return "error: " .. tostring(res) end
            return tostring(res)
        end
        local helper_out = self:_run_helper_tool(name, args)
        if helper_out ~= nil then return helper_out end
        return "error: unknown tool " .. tostring(name)
    end)
    if p_t0 then
        local nb = (ok and type(out) == "string") and #out or nil
        prof.record("tool:" .. tostring(name), prof.now_ms() - p_t0, ok, nb)
    end
    if not ok then return self:error_hint(name, args, "error: " .. tostring(out)) end
    return truncate(self:error_hint(name, args, out))
end

return M
