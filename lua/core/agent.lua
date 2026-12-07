-- Agent 循环：messages → provider → tool calls → messages。
local cjson = require("cjson")
local Prompt = require("core.prompt")
local Text = require("core.text")
local Debug = require("core.debug")
local Approval = require("core.approval")
local Compact = require("core.compact")

-- 进程内追踪账本（trace.prof）：压缩（fold）单独记一笔。
local ok_prof, prof = pcall(require, "trace.prof")
if not ok_prof then prof = nil end

local M = {}
M.__index = M

-- [诊断] 逐请求 usage 落盘开关：touch /tmp/lite-usage-trace 打开。
-- 常态关（轮末落盘就够），归因 miss_ring 时开。
local function usage_trace_enabled()
    if (os.getenv("LITE_USAGE_TRACE") or "") ~= "" then return true end
    local f = io.open("/tmp/lite-usage-trace", "r")
    if f then f:close(); return true end
    return false
end

function M.new(ctx, provider, tools, session, memory)
    local self = setmetatable({
        ctx = ctx,
        provider = provider,
        tools = tools,
        session = session,
        memory = memory,
        prompt = Prompt,
        async = false,
        _failures = {},
        _usage_trace = usage_trace_enabled(),
    }, M)
    -- tools 反过来指回 agent：compact 工具要能直接调 compaction（见 M:compact_now）。
    -- 只在这里挂一处，main.lua 的三个 Tools.new 站点就不必各自记着补。
    if tools then tools.agent = self end
    self.approval = Approval.new({
        mode = ctx.settings.approval,
        memory = memory,
        session_id = ctx.session.id,
    })
    -- [埋点] usage 第一站：包住 ctx 的回调，真 usage / 兜底估值都从这里流下来。
    -- 下一站 agent.track_usage_day → memory:add_usage_day（按天账本）。
    local settings = ctx.settings
    if settings and type(settings.on_usage) == "function" then
        local inner = settings.on_usage
        settings.on_usage = function(u, ...)
            inner(u, ...)
            self:track_usage_day(u)
            -- [诊断] 常态只在轮末落盘（见 save_usage 头注释），可 miss_ring 是
            -- 逐请求明细：轮末落盘意味着"正在跑的这一轮"的样本永远看不见，而
            -- 归因恰恰要在轮内做（round 里几十次请求）。所以留一个文件门控：
            -- touch /tmp/lite-usage-trace 就逐请求落一次，删掉即恢复常态。
            if self._usage_trace then self:save_usage() end
        end
    end
    return self
end

-- [埋点] usage 第二站：按本地日期累加到内存桶（不逐请求写盘）。
function M:track_usage_day(u)
    if type(u) ~= "table" then return false end
    local day = os.date("%Y-%m-%d")
    local acc = self._usage_day
    if not acc or acc.day ~= day then
        acc = { day = day, requests = 0, prompt = 0, completion = 0, cache_hit = 0, cache_miss = 0 }
        self._usage_day = acc
    end
    for k in pairs(acc) do
        if k ~= "day" then acc[k] = acc[k] + (tonumber(u[k]) or 0) end
    end
    acc.requests = acc.requests + 1
    return true
end

-- [埋点] usage 第三站：把内存桶并进记忆（写成功后清零，失败留给下次，不丢账）。
-- 把当日增量并进记忆桶；写成功后清零，失败留着下次重试（不丢账）。
function M:flush_usage_day()
    local acc = self._usage_day
    if not acc or acc.requests <= 0 then return false end
    if not (self.memory and self.memory.add_usage_day) then return false end
    local ok = self.memory:add_usage_day(acc, acc.day)
    if ok then
        self._usage_day = { day = acc.day, requests = 0, prompt = 0, completion = 0, cache_hit = 0, cache_miss = 0 }
    end
    return ok
end

function M:system_prompt(active_tools)
    return self.prompt.system_prompt(self.ctx, {
        tools = active_tools or self.tools:schemas(),
    })
end

function M:ensure_system(active_tools)
    local msgs = self.ctx.session.messages
    local prompt = self:system_prompt(active_tools)
    local changed = false
    if #msgs == 0 or msgs[1].role ~= "system" then
        local msg = { role = "system", content = prompt }
        table.insert(msgs, 1, msg)
        self.session:append(msg)
        changed = true
    -- 旧会话恢复出来的是旧 system prompt；不刷新的话 prompt 改动永远不生效。
    -- 只替换内存中的首条，不重复 append；下个进程启动再刷新一次即可。
    elseif msgs[1].content ~= prompt then
        msgs[1] = { role = "system", content = prompt }
        changed = true
    end
    if changed and self.ctx.settings.debug then
        self.ctx.settings.debug:log("system_prompt", {
            -- 全文 19KB 存进日志没意义（要看内容看 prompt.lua 构建结果）；
            -- 留指纹 + 长度，够判定"这轮提示是否变了"。
            content_sha = Debug.hash(prompt),
            bytes = #prompt,
            tools = active_tools and #active_tools or 0,
        })
    end
    -- 历史中意外混入的 system 消息（旧恢复逻辑会插在中间）也清掉。
    for i = #msgs, 2, -1 do
        if msgs[i].role == "system" then table.remove(msgs, i) end
    end
end

-- ---------------------------------------------------------------------------
-- 上下文压缩（低频 cache-reset）
--
-- 旧实现每轮都从最老整段切 msgs，前缀整体位移，DeepSeek 的 prompt cache 每轮
-- 都 miss —— 等于按全价重付整段历史。现在改成 Reasonix 的做法：prompt 一直
-- append-only，只在跨过阈值时压一次，压完记 baseline 继续追加。
-- ---------------------------------------------------------------------------

function M:compactor()
    if self._compactor then return self._compactor end
    local s = self.ctx.settings or {}
    local budget = tonumber(s.context_chars) or 120000

    -- 预算下限保护：压缩的可分配预算 = 预算 - 固定成本。
    -- system prompt 本身就有 4~5k 字符，工具 schema 又是 8~20k，预算设得比它们
    -- 大不了多少时，可分给"折叠区 + 尾巴"的空间连最小值都不够 → 每次压缩都是
    -- "nothing to fold" → 一路滑到硬上限丢历史。实测 budget 9000 时 prompt
    -- 8195 → 1231，代价比不压缩大得多。所以抬到固定成本（system + schema）的 3 倍。
    local fixed = self:fixed_prefix_chars()
    local floor = math.floor(self:overhead_chars() * 3)
    if budget < floor then
        if not self._budget_warned and fixed > 0 then
            self._budget_warned = true
            self.ctx:emit("compact", {
                ok = false, reason = "budget raised",
                requested = budget, effective = floor, fixed_prefix = fixed,
                schema = self:schema_chars(),
            })
        end
        budget = floor
    end

    -- 只暴露两个用户真正能调的旋钮：总预算和尾巴轮数上限。
    -- 其余比例都在 compact.DEFAULTS 里，改代码/单测可以覆盖，
    -- 但不假装它们是用户可配置项（那样的开关永远走不到）。
    self._compactor = Compact.new({
        budget_chars = budget,
        tail_turn_cap = tonumber(s.context_turns) or nil,
    })
    return self._compactor
end

-- 固定前缀的字符数：system prompt + 首条 user（钉住的那条）。
-- 这段每次请求都付费，且不能被压缩掉，所以它是预算的地板。
function M:fixed_prefix_chars()
    local msgs = self.ctx.session.messages or {}
    local n = 0
    if msgs[1] and msgs[1].role == "system" then
        n = Compact.msg_chars(msgs[1])
    end
    return n
end

-- 工具 schema 的字符数（每个请求都要重发一遍）。
--
-- 它是**纯固定成本**：既不进 session.messages，也不进召回块，所以早期实现
-- 里 budget/used/tok_per_char 全都没有它 —— 结果三个数都系统性偏小：报出来的
-- "上下文用了 38%" 实际是 60%，tok_per_char 因为分母缺 schema 而偏高 ~25%，
-- 由它换算的 token 窗口触发线也就跟着偏。30 个工具的 schema 实测 20~31k 字符，
-- 和 system prompt 一个量级，不能不记。
-- memo：按工具数缓存（helper 增删后才会变），避免每轮把 schema 表 serialize 一遍。
function M:schema_chars()
    local tools = self.tools
    if not tools then return 0 end
    local n = 0
    -- 失效键：helper 名单条数。只记"算过没有"是不够的——插件是会话里随时增删的
    -- （native wrap / 删 helper / /reload），第一次算完钉死就等于永远按旧名单记账。
    -- _helper_schemas 自身有 memo，这里多看一眼条数是常数级开销。
    local n_tools = 0
    if type(tools._helper_schemas) == "function" then
        local okh, hs = pcall(tools._helper_schemas, tools)
        if okh and type(hs) == "table" then n_tools = #hs end
    end
    if self._schema_chars_n and self._schema_chars_of == n_tools then
        return self._schema_chars_n
    end
    local ok, list = pcall(tools.schemas, tools)
    if not ok or type(list) ~= "table" then return 0 end
    local enc = require("cjson").encode
    for i = 1, #list do
        local ok2, s = pcall(enc, list[i])
        if ok2 then n = n + #s end
    end
    self._schema_chars_n = n
    self._schema_chars_of = n_tools
    return n
end

-- 插件增删后手动作废工具清单与 schema 记账（/reload 走这里）。
-- 顺带清 _helper_cache：不清的话条数不变，上面的失效键就检测不到"换了个同名插件"。
function M:reset_tool_memo()
    self._schema_chars_n = nil
    self._schema_chars_of = nil
    if self.tools then self.tools._helper_cache = nil end
end

-- 每次请求都躲不掉的固定成本：system prompt + 工具 schema。
-- budget（context_chars）是**整条请求**的字符预算，所以凡是拿"消息字符数"
-- 和 budget 比的地方，都要先减掉它，否则尾巴会被固定成本悄悄挤没。
function M:overhead_chars()
    return self:fixed_prefix_chars() + self:schema_chars()
end

local function state_key(session_id)
    return tostring(session_id) .. "/compact"
end

local function msg_anchor(m)
    if type(m) ~= "table" then return nil end
    local text = Text.content_text(m.content)
    local h = 5381
    for i = 1, #text do h = (h * 33 + text:byte(i)) % 4294967296 end
    local ids = {}
    for _, tc in ipairs(m.tool_calls or {}) do ids[#ids + 1] = tostring(tc.id or "") end
    return { role = m.role, hash = h, bytes = #text, ids = table.concat(ids, ",") }
end

local function anchor_matches(m, a)
    if type(m) ~= "table" or type(a) ~= "table" then return false end
    if m.role ~= a.role then return false end
    local text = Text.content_text(m.content)
    if #text ~= a.bytes then return false end
    local h = 5381
    for i = 1, #text do h = (h * 33 + text:byte(i)) % 4294967296 end
    if h ~= a.hash then return false end
    local ids = {}
    for _, tc in ipairs(m.tool_calls or {}) do ids[#ids + 1] = tostring(tc.id or "") end
    return table.concat(ids, ",") == a.ids
end

-- 压缩状态：{ baseline = 已折叠到第几条, digest = 摘要正文, block = 渲染块,
--              rearm_chars = 下次值得再压的规模 }
-- 优先存 KV（跨进程/重启可恢复）；没有 KV 时退回进程内。
-- 这个兜底不是可选项：状态一丢，baseline 归零，下一次请求就会把整段历史
-- 重新摘一遍 —— 每次请求多花一次摘要调用，比不压缩贵得多。
function M:compact_state()
    -- 进程内状态就是最新值（save_compact_state 同步写这里），先用它，
    -- 只有新进程/尚无状态时才回落到 KV，避免每个请求都 get+解码一次。
    local st = self._compact_state
    if type(st) ~= "table" and self.memory and self.memory.get then
        st = self.memory:get("/agent/session", state_key(self.ctx.session.id))
    end
    if type(st) ~= "table" then return nil end
    if type(st.baseline) ~= "number" then return nil end
    if type(st.digest) ~= "string" or st.digest == "" then return nil end
    if type(st.digest) == "string" and Compact.sanitize_digest then
        st.digest = Compact.sanitize_digest(st.digest)
    end
    if type(st.block) == "string" and Compact.sanitize_block then
        st.block = Compact.sanitize_block(st.block)
    end
    -- baseline 是数组下标，跨重启会失效；有 anchor 就按消息内容重新定位。
    -- 找不到锚点说明它已经被 raw_keep 截掉，digest 已覆盖更老内容，从
    -- system 后重新开始，绝不能把当前 user 切掉。
    local msgs = self.ctx.session.messages or {}
    local total = #msgs
    if st.anchor then
        local found
        for i = 1, total do
            if anchor_matches(msgs[i], st.anchor) then found = i end
        end
        st.baseline = found or 1
    elseif total > 0 and (st.baseline or 0) >= total then
        st.baseline = 1
    end
    return st
end

-- usage 落盘/恢复。挂在 agent 上而不是 context 上：context 不认识 memory，
-- memory 又只在 agent 手里。调用点只有"一轮结束"和"会话装载"两处，不逐请求写
-- —— 工具循环里一轮能发几十次请求，逐次落盘等于每轮几十次 fsync。
-- 存 permanent TTL 且 key 不在召回白名单（只放 fact/turn/working），不会进 prompt。
function M:save_usage()
    if not (self.memory and self.memory.save_usage) then return false end
    local ctx = self.ctx
    if not ctx then return false end
    local ok = self.memory:save_usage(ctx.session.id, ctx.session.usage)
    self:flush_usage_day()
    return ok
end

function M:restore_usage()
    if not (self.memory and self.memory.load_usage) then return false end
    local ctx = self.ctx
    if not ctx then return false end
    return ctx:restore_usage(self.memory:load_usage(ctx.session.id))
end

function M:save_compact_state(st)
    self._compact_state = st
    if type(st) == "table" and type(st.baseline) == "number" then
        st.anchor = msg_anchor(self.ctx.session.messages[st.baseline])
        -- 记账：压完那一刻的历史条数。compact 工具靠它判「有没有新东西」，
        -- 否则模型再按一次就白花一次摘要调用（区域一样、baseline 也不动）。
        st.n_msgs = #(self.ctx.session.messages or {})
    end
    if not (self.memory and self.memory.put) then return end
    local ttl = (self.memory.TTL and self.memory.TTL.long) or 0
    self.memory:put("/agent/session", state_key(self.ctx.session.id), st, ttl)
end

-- 发给 API 的消息必须满足 tool_calls/tool 配对：assistant 的每个 id
-- 都要有紧随其后的 tool 结果。恢复窗口/预算裁剪可能从中间切开，
-- 这里做最后一道结构修复，宁可少一条旧消息，也不能让整个请求 400。
local function repair_tool_pairs(msgs)
    local out = {}
    local i = 1
    while i <= #msgs do
        local m = msgs[i]
        if m.role == "tool" then
            -- 前面没有对应 assistant 的孤儿 tool 结果
            i = i + 1
        elseif m.role == "assistant" and type(m.tool_calls) == "table"
            and #m.tool_calls > 0 then
            local j = i + 1
            local tools = {}
            while j <= #msgs and msgs[j].role == "tool" do
                tools[#tools + 1] = msgs[j]
                j = j + 1
            end
            local expected, got = {}, {}
            for _, tc in ipairs(m.tool_calls) do
                local id = tc.id or tc["tool_call_id"]
                if id then expected[id] = true end
            end
            for _, t in ipairs(tools) do
                if expected[t.tool_call_id] then got[t.tool_call_id] = true end
            end
            local complete = true
            for id in pairs(expected) do
                if not got[id] then complete = false end
            end
            if complete then
                out[#out + 1] = m
                for _, t in ipairs(tools) do out[#out + 1] = t end
            end
            i = j
        else
            out[#out + 1] = m
            i = i + 1
        end
    end
    return out
end

-- 真正发给模型的视图：system + [摘要块] + 动态尾部窗口。
--
-- baseline 只是 compact checkpoint 的锚点，不再直接作为唯一 slice 下标：
-- 从当前消息数组末尾按预算向前装，当前 user 消息永远最后、永远保留。
-- baseline 无效（重启只恢复了最近 N 条）时从 system 后重新开始；有 digest
-- 时再按预算向前滑，避免旧绝对下标把新消息截掉。
function M:view_messages(opts)
    opts = opts or {}
    local all = self.ctx.session.messages
    local st = self:compact_state()
    local out = {}
    if all[1] and all[1].role == "system" then out[1] = all[1] end
    if st and st.block and st.block ~= "" then
        out[#out + 1] = { role = "system", content = st.block }
    end

    local from = st and (st.baseline or 0) or 0
    if from < 0 then from = 0 end
    if from > 0 and from >= #all then from = 1 end
    if from < 1 and all[1] and all[1].role == "system" then from = 1 end

    local last_user
    for i = #all, 1, -1 do
        if all[i].role == "user" then last_user = i; break end
    end

    -- 动态窗口：有 digest 时才可以丢弃未折叠的旧尾巴；没有 digest 的
    -- 普通会话仍保留完整历史，交给 hard_window/compact 兜底。
    if opts.budget and st and st.block and st.block ~= "" then
        local head = Compact.total(out) + (tonumber(opts.reserve) or 0)
            + self:schema_chars()
        local budget = math.max(1, (tonumber(opts.budget) or 0) - head)
        local start, used = #all + 1, 0
        for i = #all, from + 1, -1 do
            local chars = Compact.msg_chars(all[i])
            if used + chars > budget and start <= #all then break end
            used = used + chars
            start = i
        end
        -- 当前 turn 的 user 必须保留，即使尾部 tool 输出把它挤出预算。
        if last_user and last_user > from and start > last_user then
            start = last_user
        end
        -- tool result 不能脱离它的 assistant 调用；向前补齐配对。
        while start > from + 1 and all[start] and all[start].role == "tool" do
            start = start - 1
        end
        if start <= #all then from = start - 1 end
    end

    -- 恢复的最近消息可能从 tool 结果中间开始；没有前面的 assistant
    -- tool_calls 时，开头的 tool 消息是孤儿，必须丢掉，否则真实 API
    -- 会报 "insufficient tool messages following tool_calls"。
    while from < #all and all[from + 1] and all[from + 1].role == "tool" do
        from = from + 1
    end

    local clips
    if from < #all then clips = self:compactor():clips(all) end
    for i = from + 1, #all do
        local cap = clips and clips[i]
        if cap then
            out[#out + 1] = Compact.clip_message(all[i], cap)
        else
            out[#out + 1] = all[i]
        end
    end
    return repair_tool_pairs(out)
end

-- 摘要调用：走和主循环同一个 stream（sync 或 async 协程），
-- 刻意不传 tools —— 摘要用不到工具定义，带上只是白付 schema 的 token，
-- 而且它本来就不和主对话共享缓存前缀（opencode 的结论）。
function M:summarize(text, prompt, stream)
    if type(stream) ~= "function" then return nil, "no stream" end
    local opts = {}
    for k, v in pairs(self.ctx.settings or {}) do opts[k] = v end
    opts.temperature = 0
    opts.on_usage = self.ctx.settings and self.ctx.settings.on_usage or nil
    -- 摘要不该带上 thinking，否则输出预算被思考吃掉。
    opts.thinking = false
    opts.reasoning_effort = nil
    local msgs = {
        { role = "system", content = tostring(prompt or Compact.DIGEST_PROMPT) },
        { role = "user", content = text },
    }
    -- input_tokens 必须换成**这次摘要请求**的估算：从 settings 抄过来的是主对话
    -- 那条请求的，正常时偏大、撞墙时偏得最凶 —— 于是 output_limit 凭一个不属于
    -- 本次请求的数字算出 room≈0，max_tokens 不写，回来 content="" finish=length，
    -- 压缩路径上一句 "empty summary" 把真正原因（空间不够）吞掉了。
    opts.input_tokens = self:estimate_tokens(Compact.total(msgs))
    local assistant, err = stream(msgs, {}, opts, nil, nil)
    if not assistant then return nil, err end
    local out = tostring(assistant.content or "")
    if out == "" then
        -- 带上 finish/reasoning 长度：空摘要与"输出被截断"是两回事，报错得能分清。
        return nil, string.format("empty summary (finish=%s, reasoning %d chars, input≈%d tok)",
            tostring(assistant.finish or "?"),
            #tostring(assistant.reasoning or ""),
            opts.input_tokens or 0)
    end
    return out, nil
end

-- chars→tokens 校准比例；没有真实 usage 时返回 nil（调用方退回经验值）。
function M:tok_per_char()
    local u = self.ctx.session and self.ctx.session.usage
    local last = u and u.last
    if not last or not last.prompt or last.prompt <= 0 then return nil end
    if not self._last_request_chars or self._last_request_chars <= 0 then return nil end
    return last.prompt / self._last_request_chars
end

-- 上次请求的估算 token 数（用于诊断；没有校准数据时用经验值）。
function M:estimate_tokens(chars)
    local r = self:tok_per_char() or Compact.DEFAULT_TOK_PER_CHAR
    return math.floor((chars or 0) * r)
end

-- 这条请求装得下吗？chars 是消息字符数（不含 schema），reserve 是还没拼上的尾巴
-- （召回块 + runtime block）。
-- 口径比 request_stream 的本地自检**偏保守**：这里算 schema（工具定义也进
-- prompt_tokens），也不会因为没校准过就把未知当安全 —— 救场要一次到位，
-- 少算一点就又是「压完仍超线」的下一轮。
function M:request_fits(chars, reserve)
    local s = self.ctx.settings or {}
    local window = tonumber(s.context_window) or 0
    if window <= 0 then return true end          -- 没配窗口 = 没有可判的线
    local r = self:tok_per_char()
    if not r or r <= 0 then return true end      -- 未校准：不拿经验值当硬判决
    local est = math.floor(((chars or 0) + (tonumber(reserve) or 0)
        + self:schema_chars()) * r)
    local min_out = (self.provider and self.provider.MIN_OUT) or 1024
    return window - est - (tonumber(s.reserve_tokens) or 0) >= min_out
end

-- 丢弃优先（默认）：不摘要，靠 hard_window 从最新往回装，更老的整条丢，
-- 需要时让模型自己 recall。settings.compact=true（LITE_COMPACT=1）恢复旧策略。
function M:drop_first()
    if self._drop_first ~= nil then return self._drop_first end
    local v = (self.ctx.settings or {}).compact
    if v == nil then
        local e = os.getenv("LITE_COMPACT")
        if e == nil then
            v = false
        else
            e = tostring(e):lower()
            v = (e == "1" or e == "true" or e == "on" or e == "yes")
        end
    end
    self._drop_first = (v ~= true)
    return self._drop_first
end

-- /compact：手动把窗口滑到 budget*keep（默认 0.6），返回收缩统计。
-- 只影响发出去的请求，session.messages 与记忆一条不删 —— 这是和其他 agent 的区别：
-- 我们「压缩」= 只读缩小的窗口，老的还在记忆里，recall 就能捞回来。
-- keep=nil 表示解除，回到自动策略。
function M:manual_window(keep)
    local c = self:compactor()
    if keep == nil then
        self._window_keep = nil
        return { keep = nil, before = 0, after = 0, dropped = 0 }
    end
    keep = math.max(0.1, math.min(1, tonumber(keep) or 0.6))
    self._window_keep = keep
    local msgs = self:view_messages({ budget = c.budget })
    local before = Compact.total(msgs)
    -- 和 request_messages 同一套算术：budget*keep 是整条请求的，先扣固定成本。
    local avail = math.floor(c.budget * keep) - self:overhead_chars()
    if avail < 4000 then avail = 4000 end
    local kept, _, dropped = self:hard_window(msgs, avail)
    local after = Compact.total(kept)
    return { keep = keep, before = before, after = after, dropped = dropped,
        budget = c.budget, total = #self.ctx.session.messages }
end

-- 超阈值才压一次。返回 true 表示这次真的压了（调用方应重建视图）。
-- fold_opts 只在 compact 工具（模型点名压缩）时给：tail_turn_cap 覆盖尾巴轮数、
-- note 追加给摘要模型的关注点。自动路径不传，行为与从前逐字节一致。
function M:maybe_compact(stream, reserve, force, fold_opts)
    if not force and self:drop_first() then return false end
    local c = self:compactor()
    local st = self:compact_state()
    local view = self:view_messages()
    local used = Compact.total(view) + (tonumber(reserve) or 0) + self:schema_chars()

    -- 触发线 + 迟滞线取较大者。压完的基座若本身就贴着触发线，
    -- 不设迟滞就会"下一条消息又触发"，每轮压一次。
    local line = c:trigger()
    -- 参考 Pi/opencode：窗口减去 reserve 也是触发线；取更早的那个。
    local window = tonumber(self.ctx.settings.context_window) or 0
    local reserve_tokens = tonumber(self.ctx.settings.reserve_tokens) or 0
    if window > reserve_tokens and window > 0 then
        local ratio = self:tok_per_char()
        if ratio and ratio > 0 then
            local token_chars = math.floor((window - reserve_tokens) / ratio)
            if token_chars > 0 and token_chars < line then line = token_chars end
        end
    end
    if st and type(st.rearm_chars) == "number" and st.rearm_chars > line then
        line = st.rearm_chars
    end
    self._compact_probe = {
        used = used, line = line,
        est_tokens = self:estimate_tokens(used),
        tok_per_char = self:tok_per_char(),
    }
    if used <= line and not force then return false end

    local summarize = function(text, prompt)
        return self:summarize(text, prompt, stream)
    end
    -- fold 是重活（要调模型做摘要），单独记一笔：压缩卡顿和「模型慢」要能分开看。
    local p_t0 = prof and prof.now_ms()
    local opts = fold_opts or {}
    opts.previous_digest = st and st.digest or nil
    local res = c:fold(self.ctx.session.messages, summarize, opts)
    if prof and p_t0 then
        prof.record("compact.fold", prof.now_ms() - p_t0, res.ok,
            res.stats and res.stats.region_chars or nil)
        if res.ok then prof.count("compact.ok") else prof.count("compact.skip") end
    end
    if not res.ok then
        self._last_compact = { ok = false, reason = res.reason }
        self.ctx:emit("compact", { ok = false, reason = res.reason,
            used = used, line = line, plan = res.plan })
        return false
    end
    -- 新 baseline 必须真的有推进，否则下次还会重复压同一段。
    if st and res.baseline <= (st.baseline or 0) then
        self._last_compact = { ok = false, reason = "no progress" }
        self.ctx:emit("compact", { ok = false, reason = "no progress" })
        return false
    end

    self:save_compact_state({
        baseline = res.baseline,
        digest = res.digest,
        block = res.block,
        rearm_chars = res.rearm_chars,
        updated = os.time(),
        v = 2,
    })
    self.ctx:emit("compact", {
        ok = true, stats = res.stats, baseline = res.baseline,
        rearm_chars = res.rearm_chars,
    })
    self._last_compact = { ok = true, stats = res.stats, baseline = res.baseline }
    -- fold 也是 cache reset：digest 一换，后面整段历史都不在缓存里了。
    self.ctx:note_cache_reset("fold", {
        dropped = res.stats and res.stats.dropped_user,
        chars = res.stats and res.stats.region_chars,
    })
    -- 压缩后历史变短，插件若在外部存了索引/镜像，这里重建一次。
    if self:has_hooks("on_compact") then
        self.tools:on_compact({ stats = res.stats, baseline = res.baseline })
    end
    return true
end

-- 模型侧的压缩入口（compact 工具）：不看触发线，现在就把中段折成摘要。
--
-- 为什么要一个模型能按的开关：自动压缩只在撞到 budget 时发生。模型比谁都清楚
-- 「这个子任务收尾了，前面那 40 条调试输出不会再被引用」，但它只能干看着那段
-- 原文留在每一次请求的前缀里付全价——直到下次撞线才被动清掉。这就是论文里
-- memory 支柱和 lite 的差口：**谁来决定压哪段**。
--
-- 边界刻意保守（和 /compact 同一套账）：session.messages 一条不删，压的只是
-- 发出去的那个窗口；摘要仍走既有 fold→digest 路径，baseline/rearm/锚点/前缀
-- reset 记账全部复用，没有第二套压缩实现。
-- keep_turns：尾巴要逐字保留几轮 user（缺省沿用 settings.context_turns）。
function M:compact_now(opts)
    opts = opts or {}
    local before = #(self.ctx.session.messages or {})
    local keep = tonumber(opts.keep_turns) or tonumber(opts.keep)
    if keep and keep <= 0 then keep = nil end
    local fold_opts = {}
    if keep then fold_opts.tail_turn_cap = math.floor(keep) end
    if type(opts.note) == "string" and opts.note ~= "" then
        fold_opts.note = opts.note
    end
    -- 摘要要真发一次请求，必须有 stream。工具循环里 self._stream 就是本轮那条；
    -- 没有它（进程外的工具调用）就直说，不要造一个假摘要。
    if type(self._stream) ~= "function" then
        return false, { ok = false, reason = "no stream available to summarize with",
            messages = before }
    end
    -- 上次压完到现在一条消息都没多：区域还是那段、baseline 也不会动，
    -- 再压一次只是白花一次摘要调用。直接说「没有新东西」。
    local prev = self:compact_state()
    if prev and prev.n_msgs == before and (prev.baseline or 0) > 1 then
        return false, { ok = false, reason = "nothing new since the last fold",
            messages = before }
    end
    self._last_compact = nil
    local ok = self:maybe_compact(self._stream, 0, true, fold_opts)
    local last = self._last_compact or {}
    return ok, {
        ok = ok,
        reason = last.reason,
        stats = last.stats,
        baseline = last.baseline,
        messages = before,
    }
end

-- 硬安全上限：只在压缩没能把 prompt 拉回预算内时兜底。
-- 这是物理边界，不是策略——触发它说明有 bug 或单条消息本身超预算。
--
-- 关键：必须**保住已有的 digest**。view_messages() 的输出是
-- [system, 摘要块, ...历史]，早期的实现在这里只留 msgs[1] 再加一条丢弃提示，
-- 于是摘要被一起扔掉 —— 结果是小预算下压缩失败 → 走硬上限 → 历史被清空
-- 且连摘要都不剩（实测 prompt 8195 → 1231，模型得从头再来）。那比不压更差。
--
-- 返回 (msgs, trimmed, dropped_count)。trimmed=false 表示无可丢弃。
function M:hard_window(msgs, budget, hi_cap)
    local n = #msgs
    -- 前导的固定段：system prompt 与紧随其后的摘要块（view_messages 的布局）。
    -- 这些是压缩的产物，比中间的原始消息便宜得多，必须保留。
    local lead = 0
    if msgs[1] and msgs[1].role == "system" then lead = 1 end
    while lead < n and msgs[lead + 1].role == "system"
        and Compact.is_digest and Compact.is_digest(msgs[lead + 1]) do
        lead = lead + 1
    end

    -- 从最新往回装，直到预算用完
    local start = n + 1
    local acc = 0
    for i = n, lead + 1, -1 do
        local c = Compact.msg_chars(msgs[i])
        if (n - i + 1) > 2 and acc + c > budget then break end
        acc = acc + c
        start = i
    end
    -- 当前 turn 的 user 不能因为尾部太大被丢弃。
    local last_user
    for i = n, lead + 1, -1 do
        if msgs[i].role == "user" then last_user = i; break end
    end
    if last_user and start > last_user then start = last_user end
    -- 尾巴不能以孤立的 tool 结果开头（对应的 tool_calls 被丢了会 400）
    while start > lead + 1 and start <= n and msgs[start].role == "tool" do
        start = start - 1
    end

    -- 粘性前沿（sticky）：记住上一轮窗口的第一条，只要它还装得下就**不挪**。
    --
    -- 为什么值得（按官方缓存规则）：缓存前缀是**互相独立的完整单元**，落盘时机是
    -- 「用户输入结束位置 / 模型输出结束位置 / 检测到的公共前缀 / 长输入按固定 token
    -- 间隔」，命中要求整单元匹配 —— 所以挪动前沿**不会**让整窗作废：
    -- system+摘要那一段永远是同一个单元，一直在命中。
    -- 真正的代价是**位移量**：丢弃 k 条，[start..n] 那段原文就到了新的 token 偏移上，
    -- 旧偏移落的单元接不上；位移越小，剩下来能命中的旧单元越多。
    -- 实测（miss_ring，同一会话 24 条请求，真实 usage）：
    --   丢 ~9k tokens → 紧跟那条 miss 12936 / 8798（≈位移量，不是 prompt 大小）
    --   丢几条        → miss 248 / 267 / 290 / 341（几乎无损）
    -- 所以「不挪」省的是位移量，不是整窗；而 pin 住前沿同时保住了尾巴的单元边界对齐。
    -- 代价仍在：窗口目标降到 0.75×avail 才腾得出呼吸空间，平均少留一截原文 ——
    -- 用它换「少位移」，而不是换「少一次整窗 miss」。
    --
    -- hi_cap：呼吸上限，由调用方夹在触发线以下；不让它把请求推过触发线，
    -- 否则下一个请求又要裁，呼吸反而变成来回抖。
    -- lo：要挪就挪到位（一次退到 0.7×目标），避免「每轮只挪一条」的连续 miss。
    local hi = (hi_cap and hi_cap > budget) and hi_cap or budget
    local lo = math.floor(budget * 0.7)
    local anchor = self._hw_anchor
    local function sum_from(s0)
        local t = 0
        for i0 = s0, n do t = t + Compact.msg_chars(msgs[i0]) end
        return t
    end
    if anchor and msgs[anchor.i] and Compact.msg_chars(msgs[anchor.i]) == anchor.c
        and msgs[anchor.i].role == anchor.role
        and tostring(msgs[anchor.i].content or ""):sub(1, 32) == anchor.head then
        if sum_from(anchor.i) <= hi then
            -- 钉住锚点本身，不要 min(自然起点)：锚点比自然起点更靠后时，
            -- min 会把前沿拉回自然位置，于是下一轮又往前挪一格——白白多一次位移
            -- （每挪一格，位移点之后的旧缓存单元就换一批偏移，接不上）。
            start = anchor.i
        else
            local s0 = anchor.i
            while s0 <= n and sum_from(s0) > lo do s0 = s0 + 1 end
            if s0 <= n then start = math.max(start, s0) end
        end
        -- 前沿动过之后守卫要重跑（user 不能被丢、tool 结果不能孤立开头）
        if last_user and start > last_user then start = last_user end
        while start > lead + 1 and start <= n and msgs[start].role == "tool" do
            start = start - 1
        end
    end
    self._hw_anchor = (start <= n) and {
        i = start, c = Compact.msg_chars(msgs[start]), role = msgs[start].role,
        head = tostring(msgs[start].content or ""):sub(1, 32),
    } or nil

    -- dropped_chars：被丢弃那段的字符量 = 前沿位移量，也就是这次 trim 的**真实**
    -- 缓存代价量级（官方规则：代价≈位移，不是整窗）。调用方把它记进 last_reset，
    -- 归因时用「miss / 位移」比「reset 率」有意义得多。
    local dropped = start - 1 - lead
    if dropped < 1 then return msgs, false, 0, 0 end
    local dropped_chars = 0
    for i = lead + 1, start - 1 do
        dropped_chars = dropped_chars + Compact.msg_chars(msgs[i])
    end

    local out = {}
    for i = 1, lead do out[#out + 1] = msgs[i] end
    out[#out + 1] = {
        role = "system",
        -- 文案不带条数：同一丢弃窗口内字节稳定，前缀缓存不至于每轮全失效。
        content = "<session_context>\nPrompt hit the hard size ceiling; older message(s) were"
            .. " dropped without being summarized. Use recall(query, limit) if you need them.\n"
            .. "</session_context>",
    }
    for i = start, n do out[#out + 1] = msgs[i] end
    return repair_tool_pairs(out), true, dropped, dropped_chars
end

-- 硬裁到 budget 的 ratio 倍，并把这次位移记进 cache reset 账本。返回新的消息表
-- （裁不动返回 nil）。这就是「撞到天花板」的唯一补救动作，单独成方法是因为它
-- 踩过一次很难复现的坑：hard_window 返回 (msgs, trimmed, dropped, dropped_chars)，
-- 第一个是**消息表**不是布尔，误当 `trimmed, dropped, chars` 解包就会在这条救场
-- 路径上抛 "attempt to compare number with boolean" —— 本该救场的压缩变成整轮崩。
-- budget 是**整条请求**的预算，fixed 成本（system/digest/schema）先扣掉：
-- 不扣就会出现「按 budget*ratio 裁完，加上 system 又超线」—— 救场路径上
-- 少扣这一次 fixed 成本，等于把天花板往下挪的同时把地板往上抬。
function M:shrink_hard(ratio)
    local c = self:compactor()
    ratio = tonumber(ratio) or 0.7
    local budget = math.floor(c.budget * ratio) - self:overhead_chars()
    if budget < 0 then budget = 0 end
    local kept, trimmed, dropped, chars =
        self:hard_window(self:view_messages(), budget)
    if not trimmed then return nil end
    -- 重试换了前缀基座，必须记一次 reset：漏了它，retry 之后那条请求会被算进
    -- miss_clean，把"trim 的白付成本"摊薄。但它**不是**一次用户可见的 trim：
    -- 记进 hard_window 会让 reset_hard 虚高。真丢了消息才进 hard_window。
    self.ctx:note_cache_reset(dropped > 0 and "hard_window" or "other",
        { dropped = dropped, chars = chars, retry = true })
    return kept
end

-- 上下文重建：压缩之后**仍然**超过上限时，不是「再压一次试试」，而是按尺寸重算。
--
-- 为什么试探式救不了：maybe_compact 摘要完规模还是超线时，shrink_hard 只按
-- budget*ratio 砍一刀，然后看 hard_window 有没有 trim —— 而 sticky 前沿一旦
-- 觉得「上一轮窗口还装得下」就返回 trimmed=false，于是救场变成「宁可报错交白卷」。
-- 用户看得见的结果就是那一屏 `input 61795 leaves only 141`。
--
-- 所以这里改成算出来：目标 = min(配置的 context_chars, (window-reserve)/tok_per_char)
-- × keep（默认 0.6，就是「滑动窗口只取 60%」），先扣 fixed 成本，解除 sticky，
-- 再逐档减半（1, 1/2, 1/4, 1/8, 0）；每档都用 request_fits 真的验一次装不装得下，
-- 装得下就停（能多留就多留）。最后一档 budget=0 靠 hard_window 的地板（最后两条
-- + 本轮 user）兜底。返回重启后的消息表；连地板都装不下则返回 nil。
function M:rebuild_window(keep, reserve)
    local s = self.ctx.settings or {}
    local c = self:compactor()
    keep = tonumber(keep) or 0.6
    local target = math.floor(c.budget * keep)
    local window = tonumber(s.context_window) or 0
    local r = self:tok_per_char()
    if window > 0 and r and r > 0 then
        -- token 侧换算出的字符天花板：这才是真正的硬边界，字符预算只是代理。
        local allowed = window - (tonumber(reserve) or 0) - (tonumber(s.reserve_tokens) or 0)
            - self:schema_chars()
        local chars = math.floor(allowed / r)
        if chars > 0 and chars < target then target = chars end
    end
    if target < 0 then target = 0 end
    local before = Compact.total(self:view_messages())
    local overhead = self:overhead_chars()
    local kept, info
    for _, f in ipairs({ 1, 0.5, 0.25, 0.125, 0 }) do
        local budget = math.floor(target * f) - overhead
        if budget < 0 then budget = 0 end
        -- 解除粘性前沿：它省的是缓存位移，压不动的时候它就是障碍。
        self._hw_anchor = nil
        local k, trimmed, dropped, chars = self:hard_window(self:view_messages(), budget)
        if trimmed then
            local total = Compact.total(k)
            kept, info = k, { total = total, dropped = dropped, chars = chars, factor = f }
            if self:request_fits(total, reserve) then break end
            -- f=0 仍装不下：地板已经是「最后两条 + 本轮 user」，没有更小的合法请求了
        end
    end
    if not kept then return nil end
    -- 没真丢东西（只是换了前沿）也算一次重建：前缀基座变了，账要分开记，
    -- 否则重建的白付成本会被摊进 miss_clean。
    self.ctx:note_cache_reset(info.dropped > 0 and "hard_window" or "other",
        { dropped = info.dropped, chars = info.chars, rebuild = true })
    self.ctx:emit("compact", {
        ok = true, reason = "rebuild", dropped = info.dropped,
        chars = info.chars, before = before, after = info.total,
        factor = info.factor,
    })
    return kept, info
end

-- 组装发出去的完整消息列表：视图 + 召回块。
--
-- opts.inject_context：每个用户轮**只在第一次请求**注入召回块，工具循环的后续请求不注入
-- （模型早已见过，重复注入既打断前缀缓存又白花 token）。
-- 召回块**追加到最末尾**而不是插在会话中间 —— 原因与实测见下面 "追加到最末尾" 那段注释
-- 以及 design.md D1。todo 是工具状态，不自动注入 prompt。
function M:request_messages(text, stream, opts)
    opts = opts or {}
    local inject = opts.inject_context ~= false
    local block = ""
    if inject and self.memory then
        local query = self.prompt.recall_query(text, self.ctx.session.messages)
        local items
        block, items = self.memory:context(query, {
            -- 自动注入是「补料」，不是「换题」：命中少、门槛高（memory.lua 的
            -- 空话查询闸门只对 auto 生效），宁可这一轮不注入，也不让旧悬案
            -- 顶掉用户当前这句话。
            limit = 3,
            max_chars = 1200,
            auto = true,
            session_id = self.ctx.session.id,
            -- 自命中闸门：query 就是最新这句用户原文，所以刚落盘的自己 100% 命中；
            -- 最近两条 msg（本轮这句 + 上一条）原文都在窗口里，召回等于把 prompt
            -- 再抄一遍。实测每轮稳定白占 2~3 个名额（上限 8）。
            skip_text = text,
            skip_recent = 2,
        })
        self.ctx:emit("memory", items or {})
    end

    local reserve = #block + 200
    -- 时钟 + 轮次预算：每轮都变，只能放末尾（见下）。
    -- 工具名单只在每个用户轮的**第一次**请求里播报（此时 inject=true）：模型已经在
    -- system 里被告知去 API tools 字段核对，工具循环的后续请求再抄一遍纯属白付 token。
    local rt = self.prompt.runtime_block(self.ctx, {
        turn = opts.turn, max_turns = opts.max_turns,
        tools = inject and self.tools:schemas() or nil,
    })
    reserve = reserve + #rt + 4
    self:maybe_compact(stream, reserve, opts.force_compact)
    local c = self:compactor()
    local msgs = self:view_messages({ budget = c.budget, reserve = reserve })
    local used = Compact.total(msgs) + reserve + self:schema_chars()
    local drop_first = self:drop_first()
    -- 丢弃优先时硬线就设在触发线：不做有损摘要，超了直接从最新往回装。
    local ceiling = drop_first and c:trigger() or math.floor(c.budget * 2)
    -- [缓存] 轮内不裁：工具循环里前沿一挪，后面每次请求都要把整段历史重付一遍。
    -- 尾巴本来就在增长（新内容反正要付），可「挪前沿」是白付 —— 每个 tool 步都挪，
    -- 一轮就白付好几次。改成只在这两个时机裁：
    --   1. 用户轮**第一次**请求（inject=true）：这条请求本来就要换尾（召回块+时钟），
    --      前缀断开在这里最便宜；
    --   2. 真撞硬墙（used > 0.98×budget）：不裁就超模型上下文，只能付。
    -- 代价是轮内窗口更大、prompt 更长（缓存命中便宜，未命中才贵），换裁次减少。
    -- 实测（sim4=真实 request_messages 路径，40 轮×8 步，真实 schema 46641）：
    --   现状 320 请求裁 56 次（17.5%，与 miss_ring 真实比例 4/24 吻合）；
    --   改后同一序列裁 7 次（2.2%），均 prompt 85403→90332（+5.8%，这部分是
    --   缓存命中价；峰值仍由 0.98 硬线兜住，不到 budget）。
    -- miss_ring 真实 usage：裁那几条 miss 12863/15748，正常 tail 只有 200~2300 ——
    -- 17% 的请求吃掉约六成 miss token，所以压的是这个。
    local hard_line = math.floor(c.budget * 0.98)
    local defer_trim = (os.getenv("LITE_TRIM_TURN") or "1") ~= "0"
    if used > ceiling and (inject or not defer_trim or used > hard_line) then
        local trimmed, dropped
        -- 保留比例：LITE_KEEP_RATIO（0.3~0.95），默认丢弃优先 0.6（丢约 40% 历史）。
        local keep = tonumber(os.getenv("LITE_KEEP_RATIO") or "")
        if not keep or keep < 0.3 or keep > 0.95 then
            keep = drop_first and 0.6 or 0.8
        end
        -- 固定成本：system + schema + 召回块 + digest。budget 是**整条请求**的预算，
        -- 这些先扣掉，剩下的才是能装历史的钱。
        local st = self:compact_state()
        local head = self:overhead_chars() + (tonumber(reserve) or 0)
            + (st and #(st.block or "") or 0)
        local avail
        if self._window_keep then
            -- /compact 手动窗口：窗口从最新往回只装 budget*keep 的内容，且**每个请求都滑动**，
            -- 老消息不删不摘要，留在 session/记忆里靠 recall 取回。
            keep = self._window_keep
            ceiling = math.floor(c.budget * keep)
            avail = math.floor(c.budget * keep) - head
        else
            avail = math.floor((c.budget - head) * keep)
        end
        -- 地板：head 再大也要留住这么多原文 —— 否则丢掉的正是"眼前发生的事"，
        -- 模型连刚跑过的命令都看不见。bump 到 budget 的 10%（夹 4000）。
        local floor_chars = math.max(4000, math.floor(c.budget * 0.1))
        if avail < floor_chars then avail = floor_chars end
        -- 迟滞：丢完必须真的落回触发线以下，否则下一个请求又超线、又丢一次、
        -- 又是整段前缀 miss（实测旧公式丢完还剩 59.4k > 触发线 54.4k，33% 的
        -- 请求都在丢历史）。
        if not self._window_keep then
            -- 固定 budget/8，**不要**改成「按上轮增长自适应」：算一下就知道它绑不上。
            -- after_max = trigger - head - margin，而 keep 系给出 (budget-head)*0.6 ≈ 56k，
            -- 自适应要生效必须 margin > trigger - head - 56k ≈ 19.4k，而它的上限是
            -- 2×单次增长 ≤ 2×8192 = 16.4k（工具结果上限），单次请求增长到不了 9.7k
            -- → 改了逐字节等价（实测同序列两次 A/B 完全一致，连 miss 数都一样）。
            -- 真把它压到能绑上（窗口缩到 ~30k），可省 miss 反而翻倍（前沿位移 19→38/75）：
            -- 窗口越小，新尾内容跨过边界越频繁，而每跨一次就是一次位移
            -- （丢掉的那段 = 白付；固定段照样命中，所以是「多付位移」不是「整窗作废」）。
            -- 压 miss 的杠杆在 hard_window 的 sticky 前沿，不在这里。
            local margin = math.floor(c.budget / 8)
            local after_max = math.floor(c:trigger() - head - margin)
            -- 地板优先：after_max 跌破 floor 时**夹到 floor**，不能退回 keep 系的大值 ——
            -- 否则正是在重工具轮（要收紧的时候）迟滞静默失效，等于没改。
            if after_max < floor_chars then after_max = floor_chars end
            if avail > after_max then avail = after_max end
        end
        -- 目标窗口取 0.75×avail，把省下的 25% 当**呼吸空间**给粘性前沿用：
        -- 前沿能在这段余量里不动，就不产生位移（miss≈位移量）。手动窗口（/compact N）
        -- 不呼吸，它按用户指定的固定尺寸滑动。
        local hw_budget, hw_hi = avail, avail
        if not self._window_keep then hw_budget = math.floor(avail * 0.75) end
        local hw_chars
        msgs, trimmed, dropped, hw_chars = self:hard_window(msgs, hw_budget, hw_hi)
        if trimmed then
            -- 手动窗口（/compact N）每轮都在滑动 → 位移最大；它和自动硬上限是两回事，
            -- 分账记，否则看不出命中率是被窗口模式拖的还是被兜底拖的。
            local reset = self._window_keep and "window" or "hard_window"
            self.ctx:note_cache_reset(reset, { dropped = dropped, chars = hw_chars })
            self.ctx:emit("compact", {
                ok = false, reason = "hard ceiling", dropped = dropped,
                reset = reset,
                kept_digest = (self:compact_state() ~= nil),
            })
        end
    end

    -- 追加到**最末尾**，不要插在中间。
    --
    -- 召回内容每轮不同（随 query 变）。插在会话中间会把后面所有消息整体位移，
    -- DeepSeek 的前缀缓存从插入点往后全部失效。实测（真实 API，同一底座）：
    -- 插在最后一条 user 之前，下一轮命中 71%；追加到末尾，同一轮命中 97% ——
    -- 差的就是被位移的那段历史。末尾放 system 消息 DeepSeek 接受（已验证）。
    local out = {}
    for i = 1, #msgs do out[#out + 1] = msgs[i] end
    if block ~= "" then
        out[#out + 1] = { role = "system", content = block }
    end
    -- 时钟 + 剩余轮次：同一套理由，只能追加在末尾；模型每轮都能看到自己还剩几次工具调用。
    -- 上下文预算同理（用组装后的真实规模算），拼在同一块里，保证每轮只有一个尾部 system。
    if rt ~= "" then
        -- 不再播报上下文预算：丢窗口优先时它是纯噪声（模型每轮看到 100% 只会浪费 tokens）。
        -- 需要时设 LITE_BUDGET_HINT=1 恢复。
        if os.getenv("LITE_BUDGET_HINT") == "1" then
            local bd = self.prompt.budget_block(self.ctx, { used = Compact.total(out), budget = c.budget })
            if bd ~= "" then rt = rt .. "\n" .. bd end
        end
        out[#out + 1] = { role = "system", content = rt }
    end
    -- 本次真正发出去的规模，供下一轮用真实 usage 反推 chars→tokens。
    -- 必须计入 schema：API 回来的 prompt_tokens 包含工具定义，分母少了它，
    -- 比值会偏高 ~25%（30 个工具 ≈ 20k 字符），由它换算出的 token 触发线随之偏低。
    -- 再留一格上一轮的值：迟滞要按「上一轮长了多少」自适应，而不是拍一个固定数。
    self._prev_request_chars = self._last_request_chars
    self._last_request_chars = Compact.total(out) + self:schema_chars()
    return out
end

local function decode_args(s)
    if not s or s == "" then return {} end
    local ok, v = pcall(cjson.decode, s)
    if ok and type(v) == "table" then return v end
    return nil
end

-- 同一批工具调用连续重复这么多次，就认为模型卡住了（同一命令反复跑，结果不变）。
-- 手写循环在 128 轮里烧掉几十万 token 是常态，越早熔断越好。
M.REPEAT_LIMIT = 4
M.RESULT_REPEAT_LIMIT = 3
-- 被策略/审批拦住比「结果重复」更早熔断：重试同一调用永远同样被拦，
-- 只有人能解除（`rm .plan`、改审批策略、给权限），模型的正确动作是转人工。
M.BLOCK_LIMIT = 2

-- 「这不是没数据，是做不了」：hook 拦截、审批拒绝、策略拒绝。
-- 这类结果必须和「同一结果重复」分开算 —— 后者是模型在原地打转，
-- 前者是模型再试一百次也不会变，收尾时该让模型交代要人做什么，
-- 而不是让它对着原问题硬答一个它根本没拿到的结论。
local BLOCK_PATTERNS = {
    "^error: blocked by hook",
    "^error: tool call denied by policy",
    "^error: tool call rejected by user",
    "^error: approval required",
}

local function is_blocked(result)
    if type(result) ~= "string" then return false end
    for _, pat in ipairs(BLOCK_PATTERNS) do
        if result:find(pat) then return true end
    end
    return false
end

-- 不同命令可能产生同一结果（反复 git log/ls）。只比较调用参数抓不到；
-- 用「工具名 + 结果哈希」做无进展检测。
local function result_sig(name, result)
    local s = tostring(result or "")
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + s:byte(i)) % 4294967296
    end
    return tostring(name) .. ":" .. h .. ":" .. #s
end

local STOP_NOTE = table.concat({
    "<session_context>",
    "工具循环已停止：%s。现在没有可用工具，不要再请求工具调用。",
    "用户原问题：%s",
    "先检查上下文中已有的 tool 结果；能用就用最新结果，只有确实没有可用数据时才说无法回答。",
    "直接回答这个问题，先给结论（是/否/状态/版本），不要复述历史：",
    "1) 结论；",
    "2) 只列必要的一两条证据；",
    "3) 仅当确实需要时再给下一步。",
    "</session_context>",
}, "\n")

-- 被策略挡住时的收尾：不能说「用已有结果回答原问题」——模型手上根本没有
-- 需要用户动手才能拿到的数据。要说的是「谁拦的、用户该做什么」。
local BLOCK_NOTE = table.concat({
    "<session_context>",
    "工具循环已停止：%s。",
    "这不是「查不到数据」，而是「这件事现在做不了」：刚才的调用被权限/策略拦住了，",
    "原样重试会得到完全一样的拦截，所以别再请求工具调用，也别说已经做完了。",
    "当前没有可用工具。直接对用户说清三件事，不要复述历史：",
    "1) 是什么拦住了：工具名 + 拦截原因（一句话）；",
    "2) 用户需要做什么才能继续：给出可以直接复制执行的具体命令或操作；",
    "3) 解除之后我接着做什么（一句话）。",
    "</session_context>",
}, "\n")

-- 用户中断（Esc×2）后收尾：把悬空的 tool_calls 补成"已取消"结果。
--
-- 不补的话那条 assistant 会被 view_messages 整块丢掉，模型下一轮只看到
-- 「请用 bash 跑 sleep 45」这条 user 指令、看不到自己已经回过，于是把刚被
-- 中断的工具原样再发一遍 —— 用户的感觉就是「Esc 没生效 / 输入没反应」。
function M:abort(reason)
    local ctx = self.ctx
    local msgs = ctx.session.messages
    local note = "[cancelled by user]" .. (reason and (" " .. tostring(reason)) or "")
    for i = #msgs, 1, -1 do
        local m = msgs[i]
        if m.role == "user" then
            return 0 -- 最近一条 user 之后没有悬空工具块
        elseif m.role == "assistant" and type(m.tool_calls) == "table"
            and #m.tool_calls > 0 then
            local got = {}
            local j = i + 1
            while j <= #msgs and msgs[j].role == "tool" do
                got[msgs[j].tool_call_id] = true
                j = j + 1
            end
            local filled, at = 0, j
            for _, tc in ipairs(m.tool_calls) do
                local id = tc.id or tc["tool_call_id"]
                if id and not got[id] then
                    local msg = { role = "tool", tool_call_id = id, content = note }
                    table.insert(msgs, at, msg)
                    self.session:append(msg)
                    at = at + 1
                    filled = filled + 1
                end
            end
            return filled
        end
    end
    return 0
end

-- 循环被迫结束时，再要一次"不带工具"的收尾。
--
-- 直接 return nil, "max turns reached" 会把前面几十轮做完的事情全丢掉 ——
-- 用户只看到一句报错，得自己翻会话才知道跑到哪了。收尾请求不带 tools
-- （模型没有工具可调，只能说话），把结论落地成一条普通 assistant 消息。
-- 这额外一次请求是全新前缀，但只发生一次，值得。
function M:_finalize(stream, why, kind)
    local ctx = self.ctx
    local msgs = self:view_messages()
    -- 用 user 而不是在末尾插 system：有些网关对"system 必须在最前面"较真，
    -- 这个请求要是 400 了，前面几十轮的结果就彻底丢了。
    local question = tostring(self._text or ""):sub(1, 500)
    -- kind=blocked：调用被策略/hook 拦死，不是"没数据"，收尾要求换一套说法。
    local note = (kind == "blocked") and BLOCK_NOTE or STOP_NOTE
    msgs[#msgs + 1] = { role = "user", content = string.format(note, why, question) }

    ctx:emit("turn_limit", { reason = why, kind = kind or "repeat",
        turns = ctx.settings.max_turns })
    -- 工具轮结束时没有 end_turn（busy 还挂着），别再叠一个 turn_start。
    if not ctx.session.busy then ctx:begin_turn() end
    ctx:set_status("thinking")
    local assistant, err = stream(msgs, nil, ctx.settings,
        function(delta) ctx:emit("delta", delta) end,
        function(delta) ctx:emit("reasoning", delta) end)
    if not assistant then
        ctx:end_turn()
        -- 收尾请求本身失败时也要有话说：返回 nil 时 TUI/--once 什么都不显示，
        -- 用户看到的是整轮沉默，比一句"没收口"糟得多。
        local answer = string.format(
            "（工具循环已停止：%s；收尾请求也失败了：%s。请说\"继续\"让我接着做。）",
            why, tostring(err))
        ctx:emit("assistant", { role = "assistant", content = answer })
        if self.memory then
            self.memory:remember_turn(ctx.session.id, ctx.session.turn, self._text or "", answer, {})
            self.memory:tick()
        end
        self:save_usage()
        return answer
    end
    local answer = assistant.content or ""
    if answer:match("^%s*$") then
        -- 模型有时仍然只回一个空串/又一次工具调用，至少别让用户看到空白。
        answer = string.format("（工具循环已停止：%s。这一轮没能收口，请说\"继续\"让我接着做。）", why)
        assistant.content = answer
    end
    ctx:add_message(assistant)
    self.session:append(assistant)
    ctx:emit("assistant", assistant)
    if self.memory then
        self.memory:remember_turn(ctx.session.id, ctx.session.turn, self._text or "", answer, {})
        self.memory:tick()
        self:save_usage()
    end
    ctx:end_turn()
    return answer
end

-- 同一调用（工具+原参数）反复失败时，直说“这么重试不会变”，
-- 免得模型第三、四轮继续把一模一样的参数再发一遍。
local FAIL_NOTE_KEEP = 200

function M:_failure_note(name, raw_args, result)
    local key = tostring(name) .. "\0" .. tostring(raw_args or "")
    local rec = self._failures[key]
    local ok = type(result) == "string" and not result:match("^error")
    if ok then
        -- 后来成功了：这个坑不用写进程序性记忆。
        self._failures[key] = nil
        if rec and rec.n > 1 then
            return string.format("\n[recovered after %d failed attempts]", rec.n)
        end
        return ""
    end
    if not rec then
        local size = 0
        for _ in pairs(self._failures) do size = size + 1 end
        if size >= 100 then self._failures = {} end
        rec = { name = name, args = tostring(raw_args or ""), n = 0,
                head = tostring(result):gsub("%s+", " "):sub(1, FAIL_NOTE_KEEP) }
        self._failures[key] = rec
    end
    rec.n = rec.n + 1
    if rec.n < 2 then return "" end
    return string.format(
        "\n[this exact call has now failed %d times; the error will not change] "
            .. "Change the arguments, fix the cause, or use another tool instead of resending it.",
        rec.n)
end

-- 插件 hook 判定：没有插件声明该 hook 时整条分支都不进（纯内建场景零开销）。
function M:has_hooks(kind)
    local t = self.tools
    if not t or type(t.has_hooks) ~= "function" then return false end
    return t:has_hooks(kind) and true or false
end

-- 一次 run 收口只通知一次：--once 直接调；TUI 由 main 退出时调。
function M:session_end()
    if self._session_ended then return end
    self._session_ended = true
    -- 程序性记忆：只写“付出过代价、后来也没解决”的坑，
    -- 一次就通的随机失败不写，免得污染知识库。
    local lessons, n = {}, 0
    for _, rec in pairs(self._failures or {}) do
        if rec.n >= 2 then
            n = n + 1
            if n <= 3 then
                lessons[#lessons + 1] = string.format(
                    "- `%s %s` failed %d times in a row: %s",
                    rec.name, rec.args:gsub("%s+", " "):sub(1, 80), rec.n, rec.head)
            end
        end
    end
    if #lessons > 0 and self.memory and type(self.memory.remember_fact) == "function" then
        self.memory:remember_fact(
            "fail/" .. os.date("%Y%m%d-%H%M%S"),
            "Tool calls that kept failing this session (avoid repeating verbatim):\n"
                .. table.concat(lessons, "\n"),
            { "agent", "failure" })
    end
    if self:has_hooks("on_session_end") then
        local s = self.ctx and self.ctx.session or {}
        self.tools:on_session_end({
            id = s.id, turn = s.turn, busy = s.busy,
        })
    end
    -- 追踪账本落盘：进程一退，进程内聚合就没了。写一份快照到记忆目录
    -- （默认可写 cwd），这样 `--once` 跑完还能查「刚才那轮慢在哪」。
    if prof and prof.enabled() then
        local dir = (self.memory and self.memory.dir) or os.getenv("PWD") or "."
        -- 落盘失败不算错（只读目录/无 cjson），追踪不能反过来打断收口。
        prof.dump(dir .. "/prof.json")
    end
end

function M:_loop(text, stream)
    local ctx = self.ctx
    -- compact 工具在工具循环里被调用时，要拿当前回合的 stream 才能做摘要
    -- （summarize 没有 stream 直接回 "no stream"）。这里记一份，跨轮不必清：
    -- 旧 stream 在下一轮开始前不会被用到，而每轮开头都会覆盖它。
    self._stream = stream
    -- on_user_turn：插件可以在进模型前改写本轮输入（补环境信息、加前缀等）。
    if self:has_hooks("on_user_turn") then
        local t = self.tools:on_user_turn(text)
        if type(t) == "string" and t ~= "" then text = t end
    end
    self._text = text
    local request_tools = self.tools:schemas()
    self:ensure_system(request_tools)

    local user = { role = "user", content = text }
    ctx:add_message(user)
    self.session:append(user)

    local tool_notes = {}
    local last_sig, repeat_n = nil, 0
    -- 结果重复必须**连续**才算卡住：整轮里「同一条结果第 3 次出现」不等于原地打转，
    -- 中间夹着别的进展（读文件、跑测试）时，同一个 `git status` 输出重复很正常。
    local prev_rs, result_streak = nil, 0
    -- 同一工具连续被拦：这是"做不了"而不是"没进展"，单独计数、单独收尾。
    local blocked_tool, blocked_n = nil, 0
    -- 上下文不够时的重试次数（不是布尔）：第一次轻压、第二次狠压。
    -- 只给 1 次时，压缩本身没把输入降下来就又撞墙，后面直接返回空白。
    local MAX_OVERFLOW = 2
    local max_turns = ctx.settings.max_turns
    local token_budget = tonumber(ctx.settings.token_budget) or 0

    local function request_stream(inject, force, turn)
        local req = self:request_messages(text, stream, {
            inject_context = inject,
            force_compact = force,
            turn = turn or 1,
            max_turns = max_turns,
        })
        -- outputLimit：让 provider 知道本轮输入大概占了多少 token。
        ctx.settings.input_tokens = self:estimate_tokens(Compact.total(req))
        -- 本地就算出"留给输出的空间不够"时**不发请求**。发出去的结果必然是
        -- max_tokens 被压到地板、finish=length、content 空串；那不是 API 错误，
        -- context_overflow() 认不出来，压缩也就永远不会触发 —— 用户只看到空白。
        -- 这里自己合成一条 overflow 错误，让下面统一的压缩重试去处理。
        if self.provider.room_left then
            local room = self.provider.room_left(ctx.settings)
            local min_out = self.provider.MIN_OUT or 1024
            if room and room < min_out then
                return nil, string.format(
                    "context overflow: estimated input %d tokens leaves only %d for output "
                        .. "(window %d, reserve %d)",
                    ctx.settings.input_tokens, room,
                    tonumber(ctx.settings.context_window) or 0,
                    tonumber(ctx.settings.reserve_tokens) or 0)
            end
        end
        return stream(req, request_tools, ctx.settings,
            function(delta) ctx:emit("delta", delta) end,
            function(delta) ctx:emit("reasoning", delta) end)
    end

    -- 上下文超限的补救：先摘要压缩，压不动就硬裁到 budget 的 ratio 倍。
    -- 三条触发路径（provider 报 overflow / 本地算出没空间 / 空回复被 length 截断）
    -- 共用同一份，免得各写一遍、各自漏记 cache reset。
    -- 顺序是「摘要 → 验 → 重建」：压缩成功不代表装得下（摘要本身就有几百字符，
    -- 而且摘要换掉了原文却不一定变小）。所以压完先 request_fits 验一次，
    -- 还超线就直接重建窗口，而不是再压一次去赌。
    local function recover_context(ratio, inject)
        local compacted = self:maybe_compact(stream, 0, true)
        if compacted then
            local retry = self:request_messages(text, stream, { inject_context = inject })
            if self:request_fits(Compact.total(retry)) then return retry end
            return self:rebuild_window(ratio) or retry
        end
        return self:shrink_hard(ratio) or self:rebuild_window(ratio)
    end

    for iter = 1, max_turns do
        if token_budget > 0 then
            local u = ctx.session.usage
            if (u.prompt or 0) + (u.completion or 0) >= token_budget then
                local answer = string.format(
                    "（已达到 token 预算 %d：本任务已发 %d 请求、%d prompt tokens。提高 LITE_TOKEN_BUDGET 后继续。）",
                    token_budget, u.requests or 0, u.prompt or 0)
                ctx:add_message({ role = "assistant", content = answer })
                self.session:append({ role = "assistant", content = answer })
                ctx:emit("assistant", { role = "assistant", content = answer })
                ctx:end_turn()
                if self.memory then self:save_usage() end
                return answer
            end
        end
        ctx:begin_turn()
        local assistant, err = request_stream(iter == 1, false, iter)

        -- 上下文不够：provider 明确报过长，或本地算出没空间留输出（自己合成的
        -- 错误串）。两者都压一次再来；第一次保守（0.7），第二次更狠（0.5）——
        -- 只压一次时，压缩本身没把输入降到线下就又会撞墙，然后返回空白。
        local function squeezed()
            return self.provider.context_overflow and self.provider.context_overflow(err)
        end
        local squeezed_n = 0
        while not assistant and squeezed() and squeezed_n < MAX_OVERFLOW do
            squeezed_n = squeezed_n + 1
            self:save_usage()
            local retry_msgs = recover_context(squeezed_n == 1 and 0.7 or 0.5, iter == 1)
            if not retry_msgs then break end
            ctx.settings.input_tokens = self:estimate_tokens(Compact.total(retry_msgs))
            assistant, err = stream(retry_msgs, self.tools:schemas(), ctx.settings,
                function(delta) ctx:emit("delta", delta) end,
                function(delta) ctx:emit("reasoning", delta) end)
        end

        -- 空回复 + finish=length = 输出额度被砍断（reasoning 吃光了 max_tokens）。
        -- 这不是"模型没返回内容"，是"空间不够"：压一次给输出腾地方再问。
        if assistant and squeezed_n < MAX_OVERFLOW
            and assistant.finish == "length"
            and (assistant.content or ""):match("^%s*$") then
            squeezed_n = squeezed_n + 1
            self:save_usage()
            local retry_msgs = recover_context(squeezed_n == 1 and 0.7 or 0.5, false)
            if retry_msgs then
                ctx.settings.input_tokens = self:estimate_tokens(Compact.total(retry_msgs))
                local again, aerr = stream(retry_msgs, self.tools:schemas(), ctx.settings,
                    function(delta) ctx:emit("delta", delta) end,
                    function(delta) ctx:emit("reasoning", delta) end)
                if again then
                    assistant, err = again, nil
                else
                    -- 重试比第一次还糟：留住手里这条残片（至少 finish 信息在），
                    -- 让下面的兜底文案把它说清楚，别整轮丢掉。
                    err = aerr
                end
            end
        end

        if not assistant then
            -- 报错前也要落一次账：这一轮已经发出去的请求（含被计费的 miss）
            -- 不能因为最后一步失败就从统计里消失。
            self:save_usage()
            ctx:end_turn()
            -- 压缩到极限仍放不下：给一条能照做的收尾，而不是甩一行 API 错误
            -- 或干脆空白（`_loop` 返回 nil 时 TUI 什么都不显示）。
            if squeezed() then
                local answer = string.format(
                    "（上下文放不下：窗口 %s tokens，估算输入 %s，压了 %d 次仍不够留给输出。"
                        .. "可以 /compact 压一次、清空本轮，或开新会话继续。）",
                    tostring(ctx.settings.context_window), tostring(ctx.settings.input_tokens),
                    squeezed_n)
                ctx:add_message({ role = "assistant", content = answer })
                self.session:append({ role = "assistant", content = answer })
                ctx:emit("assistant", { role = "assistant", content = answer })
                if self.memory then
                    self.memory:remember_turn(ctx.session.id, ctx.session.turn, text, answer, tool_notes)
                    self.memory:tick()
                end
                return answer
            end
            ctx:fail(err)
            return nil, err
        end

        ctx:add_message(assistant)
        self.session:append(assistant)
        ctx:emit("assistant", assistant)

        local calls = assistant.tool_calls
        if not calls or #calls == 0 then
            local answer = assistant.content or ""
            if answer:match("^%s*$") then
                -- 压够次数还是空：别只说"没有返回内容"，把真实原因写出来，
                -- 否则用户以为是模型抽风，其实是额度/上下文不够。
                if assistant.finish == "length" then
                    answer = string.format(
                        "（输出被 max_tokens 砍断，压缩 %d 次后仍没有正文：估算输入 %s / 窗口 %s。"
                            .. "再试一次，或 /compact、开新会话。）",
                        squeezed_n, tostring(ctx.settings.input_tokens),
                        tostring(ctx.settings.context_window))
                else
                    answer = "（模型没有返回内容。）"
                end
                assistant.content = answer
            end
            if self.memory then
                self.memory:remember_turn(ctx.session.id, ctx.session.turn, text, answer, tool_notes)
                self.memory:tick()
                self:save_usage()
            end
            ctx:end_turn()
            return answer
        end

        local sig = {}
        for _, tc in ipairs(calls) do
            local fn = tc["function"] or {}
            sig[#sig + 1] = tostring(fn.name) .. "\0" .. tostring(fn.arguments)
            local name = fn.name or ""
            local args = decode_args(fn.arguments)
            local result
            if args == nil then
                -- 把原发参数串和该工具的必填项回传，模型能自己修好这条调用。
                local raw = tostring(fn.arguments or "")
                -- 保留头尾：截断总是发生在尾部，只看开头会误判成"语法写错"。
                local shown = raw
                if #raw > 400 then
                    shown = raw:sub(1, 200) .. " …[" .. #raw .. " bytes]… " .. raw:sub(-160)
                end
                result = "error: invalid tool arguments JSON (" .. #raw .. " bytes); you sent: " .. shown
                local req = {}
                if self.tools.required_args then req = self.tools:required_args(name) end
                if #req > 0 then
                    result = result .. "; required: " .. table.concat(req, ", ")
                end
                if assistant.finish == "length" then
                    -- 真因是 max_tokens 截断，不是语法错误：必须说清楚，否则模型
                    -- 会把同一段内容原样再发一遍，每次都断在同一位置。
                    local cap = self.ctx and self.ctx.settings
                        and self.ctx.settings.max_output_tokens or nil
                    result = result .. ". THE OUTPUT WAS CUT OFF BY max_tokens"
                        .. (cap and (" (" .. tostring(cap) .. ")") or "")
                        .. ": the JSON is incomplete, retrying verbatim will fail again. "
                        .. "Send a much smaller payload and finish the file in several calls: "
                        .. "write the first section, then append the rest."
                else
                    result = result .. ". Send valid JSON with these keys."
                end
            else
                ctx:set_status("tool")
                ctx:emit("tool_start", name, args)

                local function run_tool()
                    -- background 要同步返回（命令已 detach），不能 yield proc：
                    -- 前台再 poll 它就回到「120s 一到 killpg」的老路上。
                    if self.async and name == "bash" and self.tools.start_bash
                        and not self.tools.flag(args.background) then
                        local proc, perr = self.tools:start_bash(args.command or "", args)
                        if not proc then return "error: " .. tostring(perr) end
                        local out = tostring(coroutine.yield({ kind = "proc", proc = proc }) or "")
                        -- 夹了要说出来（和同步通道同一句话），不然模型以为自己拿到了 3600s。
                        if proc.bash_clamped then
                            out = out .. string.format(
                                "\n[timeout %s clamped to %ds: max is LITE_BASH_MAX=%ds]",
                                tostring(args.timeout), proc.bash_sec, self.tools.BASH_MAX)
                        end
                        return out
                    end
                    -- wait 必须走异步 proc：同步死等会冻住 TUI（状态栏不动、
                    -- Esc 排队），而 bash 工具那条路是 timeout 120 硬超时。
                    if self.async and name == "wait" and self.tools.start_wait then
                        local proc, perr = self.tools:start_wait(args)
                        if not proc then return "error: " .. tostring(perr) end
                        local out = coroutine.yield({ kind = "proc", proc = proc })
                        -- 被 Esc 打断时 exit_code=130：如实说没等满，别报「已等 300s」。
                        if proc.exit_code == 130 then
                            return "[wait] 已被中断（Esc），本片没等到点。任务：" ..
                                tostring(args.task or "")
                        end
                        return self.tools:wait_result(proc.wait_sec, args, false)
                    end
                    return self.tools:execute(name, args)
                end

                local decision = self.approval:decide(name)
                -- before_tool：插件 veto 优先于审批，命中就跳过执行（不改策略状态）。
                local veto = nil
                if self:has_hooks("before_tool") then
                    veto = self.tools:before_tool(name, args)
                end
                if veto then
                    result = "error: " .. tostring(veto)
                elseif decision == "allow" then
                    result = run_tool()
                elseif decision == "deny" then
                    result = "error: tool call denied by policy"
                elseif not self.async then
                    result = "error: approval required (non-interactive)"
                else
                    local answer = coroutine.yield({
                        kind = "approval", name = name, args = args,
                    })
                    if answer == "always" then self.approval:remember(name) end
                    if answer == "once" or answer == "always" then
                        result = run_tool()
                    else
                        result = "error: tool call rejected by user"
                    end
                end
            end
            -- after_tool：插件可改写工具结果（脱敏、截断、附加摘要）。
            if self:has_hooks("after_tool") then
                local r = self.tools:after_tool(name, args, result)
                if r ~= nil then result = r end
            end
            -- 同一参数反复失败：在结果尾巴把话说死，别再原样重发。
            local fnote = self:_failure_note(name, fn.arguments, result)
            if fnote ~= "" then result = tostring(result) .. fnote end
            ctx:emit("tool_result", name, result)
            -- 连续重复计数（不连续的重复不算卡住，见上面的 prev_rs）。
            local rs = result_sig(name, result)
            if rs == prev_rs then
                result_streak = result_streak + 1
            else
                prev_rs, result_streak = rs, 1
            end
            -- 拦截单独记账：同一工具连续被挡住，再发一百次结果也一样。
            if is_blocked(result) then
                if blocked_tool == name then
                    blocked_n = blocked_n + 1
                else
                    blocked_tool, blocked_n = name, 1
                end
            else
                blocked_tool, blocked_n = nil, 0
            end
            tool_notes[#tool_notes + 1] = {
                name = name,
                args = fn.arguments or "",
                result = tostring(result):sub(1, 400),
            }

            local msg = {
                role = "tool",
                tool_call_id = tc.id or "",
                content = result,
            }
            ctx:add_message(msg)
            self.session:append(msg)

            local att = self.tools.take_attachment and self.tools:take_attachment()
            if att then
                -- 图片只能放在 user 消息；不落 KV（base64 可能超过 1MB value 限制）。
                local image_msg = {
                    role = "user",
                    content = {
                        { type = "text", text = "[image read: " .. tostring(att.path or "") .. "]" },
                        { type = "image_url", image_url = {
                            url = "data:" .. tostring(att.mime or "image/png") .. ";base64," .. tostring(att.data or ""),
                        } },
                    },
                }
                ctx:add_message(image_msg)
                ctx:emit("image", { path = att.path, mime = att.mime })
            end
        end
        if self.memory then self.memory:tick() end
        ctx:set_status("thinking")

        -- 卡住检测：同一批工具调用连续第 REPEAT_LIMIT 次，结果也不会变，
        -- 继续跑只是空烧 token。
        local cur = table.concat(sig, "\1")
        if cur == last_sig then
            repeat_n = repeat_n + 1
        else
            last_sig, repeat_n = cur, 1
        end
        if blocked_n >= M.BLOCK_LIMIT then
            -- 转人工：原因要能直接抄给用户，别只说"重复了 N 次"。
            local why = string.format(
                "`%s` 连续 %d 次被拦（不是数据缺失，是需要用户动手才能继续）",
                tostring(blocked_tool), blocked_n)
            return self:_finalize(stream, why, "blocked")
        end
        if repeat_n >= M.REPEAT_LIMIT then
            local why = string.format("the same tool calls repeated %d times in a row", repeat_n)
            return self:_finalize(stream, why)
        end
        if result_streak >= M.RESULT_REPEAT_LIMIT then
            local why = string.format(
                "the same tool result repeated %d times in a row", result_streak)
            return self:_finalize(stream, why)
        end
    end

    return self:_finalize(stream, string.format("used all %d tool-loop turns", max_turns))
end

-- 阻塞入口：--once / 单测。
function M:run(text)
    self.async = false
    local answer, err = self:_loop(text, function(messages, tools, opts, on_delta, on_reasoning)
        return self.provider.stream(messages, tools, opts, on_delta, on_reasoning)
    end)
    self:session_end()
    return answer, err
end

-- 协程入口：TUI 驱动，yield {kind="http", req=...}。
function M:run_async(text)
    self.async = true
    return coroutine.create(function()
        return self:_loop(text, function(messages, tools, opts, on_delta, on_reasoning)
            return self.provider.stream_async(messages, tools, opts, on_delta, on_reasoning)
        end)
    end)
end

return M
