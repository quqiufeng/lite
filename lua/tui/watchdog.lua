-- 监工模式：模型有时跑完一小步就收手，把光标交回输入框等人敲「继续」。
-- 开监工后每 watchdog.sec 秒替你在输入框发一句「继续」并回车。
--
-- 纪律（不干扰正常开发）：
--   1. 只在「空闲 + 队列空 + 输入框空」时发，绝不抢用户正在打的字；
--   2. agent 忙的时候不断把 deadline 往后推，任务跑完还要等满一个周期才催；
--   3. 纯逻辑、不碰 io/终端，能在 tools/auto_unit.lua 里直接单测。
local M = {}

M.SEC = tonumber(os.getenv("LITE_WATCHDOG_SEC") or "") or 180
M.TEXT = os.getenv("LITE_WATCHDOG_TEXT") or "继续"

-- 出口：监工自己**不判**完成没完成（判据在上下文里，见下），它只是哑定时器——
-- 没有注入自检任务、没有轮次预算、没有停滞判定。
--
-- 「终止的权利交给上下文自己」落在两条线上：
--   1. 停催：判据取自上下文自己的账本——todo 全清（settled）是硬证据（模型自己写的账），
--      账本上没账时才看它末行有没有说 #完成（verdict）。监工不发明完成条件。
--   2. 停进程：**不在这里做**。cli 里没有「命中标记就退进程」的分支；模型真要收工，
--      调它本来就有的 shutdown 工具（会话/记忆/todo 都在盘上）。模型判错一次就掉窗口，
--      是人不在这儿时最贵的错误，不交给字符串匹配。
M.DONE = "#完成"
-- 模型分不清「输入框命令」和「给自己的标记」，写成 #退出 也认（但那不是让它杀进程）。
M.ALIAS = { "#退出监工", "#退出监工模式" }

-- 去掉标记后面那层 Markdown 包装（`**#完成**：…` / `` `#完成` `` / `：…`）。
-- 注意：Lua 模式是**按字节**的，`[:：]` 会把 3 字节的全角冒号当成 3 个单字节去削，
-- 削出半个字（实测直接吐 `\239\188`）。所以全角冒号只能按整串字面量比。
local ASCII_TAIL = "^[%s%*_`%-]+"
local function strip_md(s)
    local t = s:gsub(ASCII_TAIL, "")
    if t:sub(1, 1) == ":" then t = t:sub(2) end
    if t:sub(1, 3) == "\239\188\154" then t = t:sub(4) end   -- 全角冒号 U+FF1A
    return (t:gsub(ASCII_TAIL, ""))
end

-- 看最后一行非空文本，命中 #完成 就返回冒号后的结论（可空串），否则 nil。
-- 允许 Markdown 包一层（`**#完成**`、`- #完成`），模型不总是裸写。
function M.verdict(text)
    if type(text) ~= "string" then return nil end
    local last
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        if line:match("%S") then last = line end
    end
    if not last then return nil end
    last = last:gsub("^[%s%*_>`%-]+", ""):gsub("[%s%*_`]+$", "")
    local marks = { M.DONE }
    for _, a in ipairs(M.ALIAS) do marks[#marks + 1] = a end
    for _, mk in ipairs(marks) do
        if last:sub(1, #mk) == mk then
            return strip_md(last:sub(#mk + 1))
        end
    end
    return nil
end

-- 账本判据（`settled`），也是「终止权在上下文」的硬的那一半：
-- todo 列表是模型自己写的账（core/todos.lua），非空且每一条都 completed/cancelled
-- = 上下文自己说「没活了」。空账本不算（从没记过账 != 干完了）——那种情况回落到
-- verdict，也就是它自己嘴上说一句。
-- 返回一句话结论（给状态栏/提示用），没结清返回 nil。
function M.settled(items)
    if type(items) ~= "table" then return nil end
    local n = 0
    for _, it in ipairs(items) do
        n = n + 1
        local st = type(it) == "table" and it.status or nil
        if st ~= "completed" and st ~= "cancelled" then return nil end
    end
    if n == 0 then return nil end
    return string.format("账本已清（%d 条待办全部完成/取消）", n)
end

-- 停催的唯一入口：先把上下文的两条依据并起来问，谁先有话说就听谁的。
-- 返回 { why = "ledger"|"marker", reason = 一句话 } 或 nil。
function M.outlet(reply, items)
    local settled = M.settled(items)
    if settled then return { why = "ledger", reason = settled } end
    local verdict = M.verdict(reply)
    if verdict then return { why = "marker", reason = verdict } end
    return nil
end

-- 这一拍发给模型的话：还是那句「继续」，但把出口写在后面——
-- 不写它就永远不知道可以停，只能等人回来敲 #退出监工模式。
function M.prompt()
    return M.TEXT
        .. "\n\n（做完就停：如果这件事已经彻底做完，末行只写 " .. M.DONE
        .. "：<一句话结论>；todo 账本也会替你说话——全部收成 completed/cancelled 同样停催。"
        .. "要不要连进程一起收（shutdown），你自己判断，我不替你按。）"
end

-- 命令识别：开启 #监工模式；关闭走共用的 modecmd（#退出监工模式 / #退出监工）。
-- 返回 "on" / "off" / nil。
local ModeCmd = require("tui.modecmd")

function M.command(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "#监工模式" or s == "#watchdog" then return "on" end
    if s == "#watchdog off" then return "off" end
    if ModeCmd.is(s, { "监工" }) then return "off" end
    return nil
end

-- 定时器实例。tick(now, idle) 返回 true = 这一拍该发「继续」。
function M.new(sec)
    local self = { sec = sec or M.SEC, on = false, next_at = nil, fired = 0 }
    if self.sec < 5 then self.sec = 5 end

    function self:start(now)
        self.on = true
        self.fired = 0
        self.next_at = (now or os.time()) + self.sec
        return self
    end

    function self:stop()
        self.on = false
        self.next_at = nil
        return self
    end

    -- 剩余秒数（状态栏显示用）；未开启返回 nil。
    function self:left(now)
        if not self.on or not self.next_at then return nil end
        local d = self.next_at - (now or os.time())
        if d < 0 then d = 0 end
        return d
    end

    -- 落盘快照：只有「开/关 + 周期 + 时间戳」三个标量，恢复时不依赖任何进程态。
    -- 调用方负责存进 mem（见 lua/tui/loop.lua 的 watchdog_save）。
    function self:state(now)
        return { on = self.on == true, sec = self.sec, ts = now or os.time() }
    end

    -- 从快照恢复：开着的就重新起一个完整周期（不追讨关机期间欠下的那几次催）。
    -- 快照缺失 / 已关闭 / 坏数据一律落到关闭态，绝不让脏状态自己把「继续」发起来。
    function self:restore(st, now)
        if type(st) ~= "table" or st.on ~= true then return self:stop() end
        if type(st.sec) == "number" and st.sec >= 5 then self.sec = st.sec end
        return self:start(now)
    end

    function self:tick(now, idle)
        if not self.on then return false end
        now = now or os.time()
        if not idle then
            -- 忙 / 有人在打字：滑窗后推，不打断。
            self.next_at = now + self.sec
            return false
        end
        if now < self.next_at then return false end
        self.next_at = now + self.sec
        self.fired = self.fired + 1
        return true
    end

    return self
end

return M
