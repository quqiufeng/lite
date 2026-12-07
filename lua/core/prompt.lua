-- 系统 prompt 组装 + 记忆块格式化 + recall 查询构造。
-- 参考 Pi system-prompt sections 与 Reasonix prefix/recall 的稳定前缀思路。
local M = {}

local ok_prof, prof = pcall(require, "trace.prof")
if not ok_prof then prof = nil end

-- 注意：时钟/轮次预算这类每轮都变的内容不能进 system（会让 prefix cache 每轮失效），
-- 走 M.runtime_block 追加到本轮末尾。
local ORDER = { "preamble", "tools", "capabilities", "native", "rules", "memory", "project_context", "cwd" }
local DEFAULT_PROJECT_CHARS = 20000
local context_cache = {}

local function read_capped(path, max)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a") or ""
    f:close()
    if s == "" then return nil end
    if #s > max then s = s:sub(1, max) .. "\n... [truncated]" end
    return s
end

-- 项目规则文件名，按优先级查：AGENTS.md > CLAUDE.md > .lite/instructions.md
local PROJECT_FILES = { "AGENTS.md", "CLAUDE.md", ".lite/instructions.md" }

-- cwd 及其所有祖先目录，直到 /。只查 cwd 一层是早期实现：在 lua/core 这类子目录里
-- 起 lite 就读不到仓库根的 AGENTS.md，表现是规则静默全丢（不报错、不提示），
-- 所以补上向上遍历。只做去尾斜杠 + 已见目录去重（防 `//` 之类的环），不折叠 `..`。
local function ancestors(cwd)
    local out, seen = {}, {}
    local dir = tostring(cwd or "."):gsub("/+$", "")
    if dir == "" then dir = "/" end
    while dir and not seen[dir] do
        seen[dir] = true
        out[#out + 1] = dir
        if dir == "/" then break end
        local parent = dir:match("^(.*)/[^/]+$")
        if not parent or parent == "" then parent = "/" end
        dir = parent
    end
    return out
end

function M.project_context(cwd)
    local explicit = os.getenv("LITE_INSTRUCTIONS_FILE")
    local candidates = {}
    if explicit then
        if explicit == "" or explicit == "/dev/null" then return nil end
        if explicit:sub(1, 1) ~= "/" then explicit = tostring(cwd) .. "/" .. explicit end
        candidates = { explicit }
    else
        for _, dir in ipairs(ancestors(cwd)) do
            for _, name in ipairs(PROJECT_FILES) do
                candidates[#candidates + 1] = dir .. "/" .. name
            end
        end
        -- 兜底：lite 自带的那份（安装版是 $LITE_ROOT/AGENTS.md，仓库里是仓库根）。
        -- 放在向上遍历之后，项目自己的规则永远优先于通用规则。
        -- LITE_INSTRUCTIONS_FALLBACK=0 可关：这份有十几 KB，临时目录/回归测试里
        -- 白付前缀 token，还会顶高 compactor 的预算下限（floor = overhead*3），
        -- 把"一定溢出"的用例顶成"装得下"，掩盖真正的压缩行为。
        local fb = os.getenv("LITE_INSTRUCTIONS_FALLBACK")
        local root = os.getenv("LITE_ROOT")
        if fb ~= "0" and fb ~= "false" and fb ~= "off" and root and root ~= "" then
            candidates[#candidates + 1] = root:gsub("/+$", "") .. "/AGENTS.md"
        end
    end

    local cap = tonumber(os.getenv("LITE_INSTRUCTIONS_CHARS")) or DEFAULT_PROJECT_CHARS
    -- 缓存键不能只是"读过没有"：AGENTS.md 改了而这里还吐旧字节，模型就整晚
    -- 按过期规则办事，且没人看得出来（早期版本正是这样，一次进程活到底）。
    -- 改成每次重读 + 字节比对：内容没变就复用同一张表 —— system prompt 仍然
    -- 逐字节稳定，prefix cache 照旧命中；真改了才换，换一次付一次前缀 miss，
    -- 这比"永不更新"便宜得多。读的是 ≤cap 的本地文件，一次/轮，成本可忽略。
    for _, path in ipairs(candidates) do
        local text = read_capped(path, cap)
        if text then
            local cached = context_cache[path]
            if cached and cached.content == text then return cached end
            local ctx = { path = path, content = text }
            context_cache[path] = ctx
            return ctx
        end
        -- 文件没了/空了：清掉缓存，否则删了 AGENTS.md 还会被旧内容顶住。
        context_cache[path] = nil
    end
    return nil
end

local RULES = {
    "Inspect the workspace before changing it; read a file before editing.",
    "bash runs on the host with the workspace as cwd; it can reach the network and filesystem and is not sandboxed unless the user enables it.",
    "Do not assume commands are sandboxed or auto-approved; avoid destructive operations unless asked.",
    "Use edit for small changes; write only for new files or full rewrites.",
    "Tool output is truncated; narrow reads and commands when output is large.",
    "read handles files, directories, and images; text reads stay inside the workspace, images may also come from temp dirs.",
    "Be concise, use the user's language, and show file paths clearly.",
    "For simple yes/no/status/version questions, answer directly from the latest evidence; use at most one targeted check (git log -1, lite --version, stat). Do not repeat git log/status or dump whole scripts.",
    "For live external data use web; if truncated, retry with a larger max_chars or a more specific URL. Never inspect git/repo docs for live data, and never invent it.",
    "Newest tool results and current files override older memory or summaries; verify stale facts instead of repeating them.",
    "The current request overrides any older unfinished task: do not resume, verify, commit, or report it unless asked.",
    "For read-only requests (read, inspect, list, summarize), do not run tests/builds or modify files unless asked; do not turn it into an unrequested audit.",
    "If the request has multiple parts or sources, address every part in the final answer; never silently drop one.",
    "After git log, summarize the relevant commits instead of only running the command.",
    "If two consecutive tool results add no new information, stop inspecting and answer.",
    "For multi-step work keep a todo list; one item in_progress at a time.",
    "You may be invoked by serve/wake without a user; report what you did and leave durable state in memory/todos.",
}

function M.sections(ctx, opts)
    opts = opts or {}
    local cwd = ctx.session.cwd or "."

    -- 工具**名单**不进 system：helper 增删一个插件就会让这段字节变一次，
    -- 于是 system prompt 整段前缀缓存作废（一次 helper 变动 = 整晚 miss）。
    -- 名字表改由 runtime_block 追加在本轮末尾（见 M.runtime_block），
    -- system 因此与工具集无关，可以做到逐字节常量。
    local tools = "Each tool's name, description, parameters, and defaults are sent in the API " ..
        "`tools` field, which is authoritative. Use exactly those names."

    local rules = {}
    for _, r in ipairs(RULES) do rules[#rules + 1] = "- " .. r end

    local project = M.project_context(cwd)

    return {
        preamble = "You are lite, a concise terminal coding agent running in the user's workspace. " ..
            "Help the user inspect files, run commands, and modify code.",
        tools = tools,
        capabilities = table.concat({
            "You can act on the user's machine, not just chat:",
            "- Inspect and change the workspace with bash/read/write/edit; bash runs on the host.",
            "- Operate local processes and network; when DISPLAY is available, use ffi/x11.lua and ffi/xdo.lua (LuaJIT FFI to libX11/libxdo) for window focus, mouse, keyboard, and screenshots without xdotool/wmctrl.",
            "- Read images (JPEG/PNG/GIF/WebP), OCR Chinese/English text with the ocr tool, and resize with the bundled native image library.",
            "- Extend yourself: bind any installed system .so with LuaJIT FFI, or use native to write C/C++, compile helper/<name>.so, write a Lua wrapper + schema, and immediately call the new tool.",
            "- Maintain a todo list and persist/recall durable facts in workspace memory.",
            "- In serve/wake mode you may run without a user present.",
            "- Sandbox/approval policy still applies: bash may be sandboxed, native/FFI runs in-process and needs approval when configured.",
        }, "\n"),
        native = table.concat({
            "Use this self-extension flow only when built-in tools and system libraries are insufficient.",
            "1. Write C or C++ exporting: char *lite_helper(const char *input); and optionally void lite_helper_free(char *out); input/output are UTF-8 strings, usually JSON.",
            "2. Build: native(action=\"build\", name=\"x\", code=..., lang=\"c\", libs={\"m\"}). Default scope=local writes <cwd>/helper; scope=global writes $LITE_ROOT/helper.",
            "3. Test directly: native(action=\"run\", name=\"x\", input=\"...\"). Read the returned string and fix the code if needed.",
            "4. Make it a real tool: native(action=\"wrap\", name=\"x\", lua=..., description=..., parameters={...}). The Lua chunk must return { run = function(args, env) ... end }; it is discovered immediately as x(...).",
            "5. env fields: cwd, helper_dir, scope, ffi, load(name) for the latest .so (declare symbols with env.ffi.cdef), call(name, input) for a native helper.",
            "6. Rebuild creates a new .so path and the next call uses it; no restart. Plugins may also be placed manually in <cwd>/helper (preferred) or $LITE_ROOT/helper.",
            "7. You may also compile manually with bash (cc -shared -fPIC ...), and call a workspace .so with luajit -e/ffi.load.",
            "Native helpers run in-process and are not sandboxed; keep them narrow, prefer existing tools first, and respect approval.",
        }, "\n"),
        rules = table.concat(rules, "\n"),
        memory = "You have persistent local memory for this workspace (mem.bin). " ..
            "A <memory> message may be inserted with entries retrieved for the current request; " ..
            "it can be stale, so use it only when relevant. The prompt keeps only recent turns; " ..
            "older turns live in memory. To read them in order use history(limit, offset, role); " ..
            "recall(query) is scored keyword hits, not a timeline. remember(...) persists durable facts.",
        project_context = project and string.format(
            "Project-specific instructions from %s:\n<project_instructions path=\"%s\">\n%s\n</project_instructions>",
            project.path, project.path, project.content) or "",
        cwd = tostring(cwd),
    }
end

function M.render(sections)
    local out = { sections.preamble or "" }
    for _, name in ipairs(ORDER) do
        if name ~= "preamble" then
            local content = sections[name]
            if content and content ~= "" then
                out[#out + 1] = string.format("<%s>\n%s\n</%s>", name, content, name)
            end
        end
    end
    return table.concat(out, "\n\n")
end

function M.system_prompt(ctx, opts)
    if not prof then return M.render(M.sections(ctx, opts)) end
    -- 组 prompt 要读文件（AGENTS.md/项目上下文）、扫工具清单，慢的时候是次/秒级；
    -- 字节数顺便记下来，prompt 变大是 prefix cache 失效的先兆。
    local t0 = prof.now_ms()
    local ok, out = pcall(M.render, M.sections(ctx, opts))
    prof.record("prompt.build", prof.now_ms() - t0, ok,
        type(out) == "string" and #out or nil)
    if not ok then error(out, 0) end
    return out
end

-- 大数字读得快才有人看：128432 → 128.4k，1240000 → 1.2M。
local function short_num(n)
    n = tonumber(n) or 0
    if n >= 1e6 then return string.format("%.1fM", n / 1e6) end
    if n >= 1e4 then return string.format("%.1fk", n / 1e3) end
    return tostring(math.floor(n))
end

local function short_span(sec)
    sec = math.floor(tonumber(sec) or 0)
    if sec < 60 then return sec .. "s" end
    if sec < 3600 then return string.format("%dm", sec / 60) end
    return string.format("%.1fh", sec / 3600)
end

-- 每轮易变上下文：本地时钟 + 循环预算。作为本轮最后一条 system 消息追加，
-- 让 system prompt（前缀）保持字节稳定，命中 provider 的 prefix cache。
function M.runtime_block(ctx, opts)
    opts = opts or {}
    local lines = { "Current local date/time: " .. os.date("%Y-%m-%d %A %H:%M:%S %Z") .. "." }
    -- 工具名单放这里而不是 system：这块本来每轮都在变（时钟），多一行名字不多付
    -- 一次缓存；而 system 因为不再含名单而变成常量，helper 增删插件也不会再把它打散。
    local names = {}
    for _, schema in ipairs(opts.tools or {}) do
        local fn = schema["function"] or {}
        if fn.name then names[#names + 1] = fn.name end
    end
    if #names > 0 then
        lines[#lines + 1] = "Tool names available in this process: " .. table.concat(names, ", ") .. "."
    end
    -- 模式开着时，把「开着什么 + 拿什么关」写进上下文。光在工具清单里有 modes 不够：
    -- 模型不会自己去看状态栏，结果是关早了，或者一直开着不管；更糟的是去 bash 里 kill 轮询进程。
    -- 开着的模式与关法同源（core/modes.lua 的名字表 + `modes` 工具）。
    local states = ctx and ctx.settings and ctx.settings.mode_states
    local on = type(states) == "function" and states() or nil
    if on and #on > 0 then
        local Modes = require("core.modes")
        -- 举例用第一个开着的模式名，模型照抄就有效；全关/单关两种写法都写出来，
        -- 否则它只知道「有个 modes 工具」，参数还得自己猜。
        local one = string.format('{"mode":"%s"}', on[1])
        lines[#lines + 1] = string.format(
            "TUI mode(s) currently ON: %s. Terminate them by calling the `modes` tool: "
            .. "`modes {}` switches off every mode that is on, `modes %s` just %s "
            .. "(same as the user typing `#退出`). Do not kill the polling process with bash — "
            .. "the tool reports what actually closed.",
            Modes.describe(on), one, Modes.label(on[1]))
    end
    -- meter：会话累计花了多少。模型看不见账单就会一直读大文件、反复重试——
    -- 论文里这叫 model-facing cost，靠它自己收敛比靠外层砍 turn 有效。
    -- 数字取自 ctx.session.usage（跨 /reboot 由 restore_usage 接回），
    -- 只报"能自己核对的量"：请求数 / token / 本进程活了多久，不编单价。
    local usage = ctx and ctx.session and ctx.session.usage
    if type(usage) == "table" and (tonumber(usage.requests) or 0) > 0 then
        local pt = (tonumber(usage.prompt) or 0) + (tonumber(usage.completion) or 0)
        local hit = tonumber(usage.cache_hit) or 0
        local miss = tonumber(usage.cache_miss) or 0
        local bits = {
            string.format("%d request(s)", usage.requests),
            string.format("%s tokens", short_num(pt)),
        }
        if hit + miss > 0 then
            bits[#bits + 1] = string.format("cache hit %.0f%%", hit / (hit + miss) * 100)
        end
        local started = tonumber(ctx.session.started_at)
        if started and started > 0 then
            bits[#bits + 1] = "process up " .. short_span(os.time() - started)
        end
        lines[#lines + 1] = "Session meter: " .. table.concat(bits, " · ")
            .. ". That is real money: spend it on what you cannot get from one `bash grep`."
    end
    local turn = tonumber(opts.turn)
    local max_turns = tonumber(opts.max_turns)
        or tonumber(ctx and ctx.settings and ctx.settings.max_turns)
    if turn and max_turns then
        lines[#lines + 1] = string.format(
            "Tool-loop turn %d/%d: %d turn(s) left before the loop stops and you must answer with what you have.",
            turn, max_turns, math.max(max_turns - turn, 0))
    end
    return table.concat(lines, "\n")
end

-- 上下文预算：与 runtime_block 一样每轮都在变，只能追加在末尾。
-- 模型要能自己判断"还能塞多少、什么时候会被压缩"，否则它会一直读大文件、
-- 直到 harness 在它不知情的时候把历史压成摘要。
function M.budget_block(ctx, opts)
    opts = opts or {}
    local used = tonumber(opts.used)
    local budget = tonumber(opts.budget)
        or tonumber(ctx and ctx.settings and ctx.settings.context_chars)
    if not used or not budget or budget <= 0 then return "" end
    local left = budget - used
    local line
    if left >= 0 then
        line = string.format("Context budget: %d/%d chars used (%.0f%%); %d chars left before compaction",
            used, budget, used / budget * 100, left)
    else
        line = string.format("Context budget: %d/%d chars used; over by %d chars, compaction is due",
            used, budget, -left)
    end
    local ratio = tonumber(opts.tok_per_char)
    if ratio and ratio > 0 then
        line = line .. string.format(" (~%d tokens left).", math.floor(math.max(left, 0) * ratio))
    else
        line = line .. "."
    end
    return line
end

-- 记忆块：预算内注入，明确告知可能过期并提示 recall。
function M.memory_block(items, opts)
    if not items or #items == 0 then return "" end
    opts = opts or {}
    local max_chars = tonumber(opts.max_chars) or 2400
    local item_chars = tonumber(opts.item_chars) or 400

    -- 前言两档：预算紧（<600 字）时只留一句，否则连「旧悬案不等于当前任务」
    -- 这层意思都吃掉条目名额，等于把补料预算全花在免责声明上。
    local lines
    if max_chars < 600 then
        lines = {
            "<retrieved_memory>",
            "Recalled memory — NOT the current task; use only if it directly helps:",
        }
    else
        lines = {
            "<retrieved_memory>",
            "Background notes from local memory. These are NOT the current task:",
            "the task is whatever the user's latest message asks for. Do not switch",
            "to an item here just because it looks unfinished or says it awaits a",
            "decision — such notes are usually old and already resolved. Use an item",
            "only if it directly helps with the current question, otherwise ignore it",
            "(they may be stale):",
        }
    end
    -- 尾部提示：原先写的是「Call recall(query, limit) if you need more older
    -- context.」——它把「更早的上下文」这个需求无条件指向 recall，而 recall 是
    -- 关键词打分、无时序、被截断，给不出顺序；模型因此拿它翻历史（用户原话
    -- 「老子给你的提示词是什么」被 recall 当事实检索，返回旧 turn 的答案当现行
    -- 事实）。顺序需求一律指向 history。
    local HINT = "Need earlier context in order? Use history(limit, offset, role); "
        .. "recall(query) is scored keyword hits, not a timeline."
    -- 前言整段都要计入预算：只减掉两行会让块体溢出 max_chars 一个前言的量。
    -- 尾部两行（history/recall 提示 + 闭合标签）先扣，条目才不会被挤到标签外。
    local used = 0
    for _, l in ipairs(lines) do used = used + #l + 1 end
    local tail = #HINT + 1 + #"</retrieved_memory>" + 1
    used = used + tail
    for _, it in ipairs(items) do
        local text = tostring(it.text or ""):gsub("%s+", " ")
        if #text > item_chars then text = text:sub(1, item_chars) .. "..." end
        -- (old summary) 挂的是「这是什么」而不是「这值多少」：模型读到的每一行都得
        -- 自带时态，否则它分不清"用户在问的事"和"八轮前的一句半截结论"。
        local mark = it.old and "(old summary) " or ""
        local line = string.format("- [%s] %s%s", tostring(it.key or "?"), mark, text)
        if used + #line + 1 > max_chars then break end
        lines[#lines + 1] = line
        used = used + #line + 1
    end
    lines[#lines + 1] = HINT
    lines[#lines + 1] = "</retrieved_memory>"
    return table.concat(lines, "\n")
end

-- 短追问带上上一轮 user，提升“继续/那个”这类指代的召回。
function M.recall_query(text, messages)
    local latest = tostring(text or "")
    local prev
    local n = #(messages or {})
    for i = n - 1, 1, -1 do
        local m = messages[i]
        if m.role == "user" and type(m.content) == "string" and m.content ~= latest then
            prev = m.content
            break
        end
    end
    local q = latest
    if prev and #latest < 80 then
        q = latest .. "\n" .. tostring(prev):sub(1, 200)
    end
    return q:sub(1, 600)
end

return M
