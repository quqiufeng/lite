-- 持续监控（monitor）：定时唤醒 + 自主判断 + 自动停。
--
-- 和监工模式（watchdog）的区别是**判据**，不是名字：
--   watchdog 的判据是「lite 空闲」——空闲不等于活没干完，所以它只能无脑发「继续」，
--            而且「做完了」这个信号它看不见，唯一出口是手动 #退出监工模式。
--   monitor  的判据是「模型自己说完成没完成」：每轮唤醒注入的是
--            「指令 + 上次结论 + 剩余轮次」，模型答完由 result() 解析末行标记决定
--            —— 完成 → stop；没完成 → 下一个 sleep（这个等待由模型自己在上下文里
--            跑一次 `sleep W`，人看得见；定时器只做兜底，见 M.WAIT_MAX）。这才是
--            「智能」的来源：不靠外层猜，靠模型每轮自己重新判断。
--
-- 但**模型的判断不能当唯一起因**（它可能永远说「就快好了」），所以并列三条外部停止，
-- 一条都不依赖模型自觉：
--   停滞：连续 K 轮结论一字不差 → 模型也推不动了，停手报人，别无限催；
--   轮次：rounds >= max_rounds → 预算用光；
--   时限：到 until_ts → 到点收工。
-- 四条出口统一走 stop()，reason 落盘，事后只看日志就知道「怎么停的」。
--
-- 纯逻辑、不碰 io/终端：能在 tools/auto_unit.lua 里直接单测（同 watchdog.lua）。
local M = {}

M.SEC = tonumber(os.getenv("LITE_MONITOR_SEC") or "") or 300
M.MAX_ROUNDS = tonumber(os.getenv("LITE_MONITOR_MAX_ROUNDS") or "") or 12
M.STALL = tonumber(os.getenv("LITE_MONITOR_STALL") or "") or 3

-- 三态标记：模型必须在末行写其中一个，外层只认这三个字面量。
-- 写成「#监控…」是为了和普通正文区分开：模型偶尔会在解释里提到「结束」，
-- 但不会平白无故打出这个带井号的标记。**认哪一行见 M.judge**：只读最后一行非空文本。
M.DONE = "#监控结束"
M.GIVEUP = "#监控放弃"
M.CONTINUE = "#监控继续"

-- 判据表：顺序即「行首规范化写法」的优先级（三者互不为前缀，实际不会撞）。
M.MARKS = {
    { "done", M.DONE }, { "giveup", M.GIVEUP }, { "continue", M.CONTINUE },
}

-- 等待摆在上下文里（见 self:prompt 的第一行）：每轮开头让模型自己跑一次 `bash sleep W`，
-- 人能在转录里看见「这一拍在等」，而不是盯一个不动的屏幕。
-- W 封顶 100：bash 工具是 `timeout 120` 硬超时（lua/core/tools.lua:M:bash），
-- sleep 超过它会被 exit 124 杀掉、还得白烧一轮。间隔比 W 长的那部分由事件循环定时器补
-- （next_at 到点才 fire），封顶只是把等待挪进上下文，不会让 cadence 变快。
M.WAIT_MAX = tonumber(os.getenv("LITE_MONITOR_WAIT_MAX") or "") or 100

function M.wait_sec(sec)
    sec = tonumber(sec) or 0
    if sec < 0 then sec = 0 end
    if sec > M.WAIT_MAX then return M.WAIT_MAX end
    return math.floor(sec)
end

local ModeCmd = require("tui.modecmd")

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 指纹：判断「这一轮结论和上一轮一不一样」，用来数停滞。
-- 只抹空白与标点差异，不抹数字——数字变了就是有变化，那正是要看见的。
local function fingerprint(s)
    s = trim(s or "")
    s = s:gsub("%s+", "")
    return s
end

-- 去 Markdown 包装（`**#监控结束**`、`` `#监控继续` ``、`- #监控结束`、`：结论`）。
-- 两个坑（watchdog.lua:strip_md 踩过，这里照抄结论）：
--   1 模型不总是裸写标记，会包一层强调符号或写成列表项；
--   2 Lua 字符类**按字节**，`[:：]` 会把 3 字节的全角冒号削成半个字（实测吐 \239\188）。
-- 所以 ASCII 装饰用字符类削，全角冒号只能按整串字面量比。
local ASCII_TAIL = "^[%s%*_`>%-]+"
local COLON_FW = "\239\188\154"

local function strip_md(s)
    local t = s:gsub(ASCII_TAIL, "")
    if t:sub(1, 1) == ":" then t = t:sub(2) end
    if t:sub(1, 3) == COLON_FW then t = t:sub(4) end
    return (t:gsub(ASCII_TAIL, ""))
end

-- 最后一行**有内容**的文本（纯空白的尾行不算）。
local function last_line(text)
    local last
    for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
        if line:match("%S") then last = line end
    end
    return last
end

-- sub 在 s 里最后一次出现的位置（纯字面量，不解释模式）。
local function find_last(s, sub)
    local pos, init = nil, 1
    while true do
        local i = s:find(sub, init, true)
        if not i then return pos end
        pos, init = i, i + 1
    end
end

-- 命令解析：`#监控 <指令> [--every 秒] [--rounds N]`；`#退出监控` 关。
-- 返回 { on = true, text = …, sec = …, rounds = … } / "on"（只给了 #监控，缺指令）
--    / "off" / nil（不是监控命令）。
-- 两个头等价：中文 `#监控`（用户敲的）和 `#monitor`（模型/脚本里常写的英文名，同 watchdog）。
function M.command(s)
    if type(s) ~= "string" then return nil end
    s = trim(s)
    if ModeCmd.is(s, { "监控" }) then return "off" end
    local body
    for _, head in ipairs({ "#监控", "#monitor" }) do
        if s:sub(1, #head) == head then body = s:sub(#head + 1); break end
    end
    if body == nil then return nil end
    local sec, rounds
    -- `--every 120` 与 `--every=120` 都认：两种写法模型都用。
    body = body:gsub("%-%-every%s*=?%s*(%d+)", function(v) sec = tonumber(v); return " " end)
    body = body:gsub("%-%-rounds%s*=?%s*(%d+)", function(v) rounds = tonumber(v); return " " end)
    body = trim(body)
    if body == "" then return "on" end
    if body == "off" or body == "关" or body == "关闭" then return "off" end
    -- 「#监控模式」不是监控命令：带「模式」的开关名留给别的模式用（监工/微信/语音），
    -- 这里吞掉会让人以为 #监控模式 能开监控，实际开的是「盯『模式』这两个字」。
    if body == "模式" then return nil end
    return { on = true, text = body, sec = sec, rounds = rounds }
end

-- 末行标记 → (kind, 结论)。kind = "done"/"giveup"/"continue"；没有标记返回 nil。
--
-- **判据只读最后一行非空文本**：契约就是「末行只写三者之一」，判据必须跟着这句话走。
-- 早先这里是全文 find，于是模型在正文里复述一遍格式（「我末行会写 #监控结束：…」）就被
-- 当成答复——而方向恰好是最坏的那种：提前收工。改成末行之后，正文提到标记不再算数；
-- 末行把标记写在句尾（「都清理完了 #监控结束」）仍然认，因为那句在末行。
--
-- 同一末行里有多个标记：行首那个优先（规范写法），否则取最靠后的一个。
-- 不按 done > giveup > continue 的优先级猜——把「继续」读成「结束」比多问一轮贵得多。
function M.judge(text)
    if type(text) ~= "string" then return nil end
    local line = last_line(text)
    if not line then return nil end
    line = strip_md(line)
    for _, pair in ipairs(M.MARKS) do
        if line:sub(1, #pair[2]) == pair[2] then
            return pair[1], strip_md(line:sub(#pair[2] + 1))
        end
    end
    local kind, pos, mk
    for _, pair in ipairs(M.MARKS) do
        local hit = find_last(line, pair[2])
        if hit and (not pos or hit > pos) then kind, pos, mk = pair[1], hit, pair[2] end
    end
    if not kind then return nil end
    return kind, strip_md(line:sub(pos + #mk))
end

function M.new(sec, max_rounds)
    local self = {
        on = false,
        sec = sec or M.SEC,
        max_rounds = max_rounds or M.MAX_ROUNDS,
        stall_sec = M.STALL,
        rounds = 0, stall = 0, reason = nil,
    }
    if self.sec < 5 then self.sec = 5 end
    if self.max_rounds < 1 then self.max_rounds = 1 end

    -- until 用「秒数」而不是时间戳落盘：重启后按新 now 重算，不至于一启动就过期。
    function self:start(text, opts, now)
        opts = opts or {}
        now = now or os.time()
        self.on = true
        self.text = text
        self.sec = opts.sec or self.sec
        if self.sec < 5 then self.sec = 5 end
        self.max_rounds = opts.rounds or self.max_rounds
        if self.max_rounds < 1 then self.max_rounds = 1 end
        self.rounds = 0
        self.stall = 0
        self.reason = nil
        self.last, self.last_fp = nil, nil
        self.started = now
        self.next_at = now + self.sec
        self.until_ts = now + (self.sec * self.max_rounds * 2)
        return self
    end

    function self:stop(reason, now)
        self.on = false
        self.reason = reason
        self.stopped_at = now or os.time()
        self.next_at = nil
        return self
    end

    -- 剩余秒数（状态栏用）；未开启返回 nil。
    function self:left(now)
        if not self.on or not self.next_at then return nil end
        local d = self.next_at - (now or os.time())
        if d < 0 then d = 0 end
        return d
    end

    function self:label()
        if not self.on then return nil end
        return string.format("mon:%d/%d", self.rounds, self.max_rounds)
    end

    -- 一拍。返回 "fire"（该注入这一轮）/ "stopped"（触发了外部停止，看 self.reason）
    --    / nil（还不到点，或忙/有人在打字 → 滑窗后推，不打断）。
    -- 硬上限先于 idle 判定：agent 一直忙也要能按时停，不能因为忙就永远不停。
    --
    -- own_round：忙的是**监控自己刚注入的那一轮**（不是用户在打字/在跑别的活）。
    -- 这种情况**不许后推 next_at**：后推就变成「这一轮跑完，再等满一拍」，
    -- 而这一轮的等待本来就摆在上下文里（prompt 让模型自己 sleep），叠上定时器就翻倍。
    -- 用户侧的活动（打字、排队消息、别的任务）仍然后推——那才是「别抢人的话」。
    function self:tick(now, idle, own_round)
        if not self.on then return nil end
        now = now or os.time()
        if self.until_ts and now >= self.until_ts then
            self:stop("expired", now); return "stopped"
        end
        if self.rounds >= self.max_rounds then
            self:stop("limit", now); return "stopped"
        end
        if not idle then
            if not own_round then self.next_at = now + self.sec end
            return nil
        end
        if now < self.next_at then return nil end
        self.next_at = now + self.sec
        self.rounds = self.rounds + 1
        return "fire"
    end

    -- 注入给模型的这一轮提示：**轻量**——三行，一行一句，不带格式长文。
    -- 它只是「基于当前上下文的一次提醒」：指令是什么、上次判到哪儿、预算还剩几轮，
    -- 所以模型接着自己那条线往下看就行，不用重读一套说明。
    -- 只有第一轮才展开末行标记的写法（之后每轮重复这段，等于 N 轮往上下文里灌 N 份同样的长文，
    -- 还会把真正的上下文挤出去）；后续各轮把三选一压成一行给个提示就够。
    function self:prompt(now)
        now = now or os.time()
        local left = math.max(0, self.max_rounds - self.rounds + 1)
        local head = string.format("[监控 %d/%d · 还剩 %d 轮] %s", self.rounds,
            self.max_rounds, left, self.text)
        local last = self.last
            and string.format("上次（%s）：%s", os.date("%H:%M", self.last_ts or now), self.last)
            or "上次：无（第一轮）"
        -- 上一轮没给标记不算答复，这一轮单独一行点出来：不说清楚它会以为问过了。
        local nag = (self.noanswer or 0) > 0
            and string.format("上一轮没拿到明确答复（第 %d 次），这一轮必须给出末行结论。",
                self.noanswer) or ""
        -- 等待要摆在上下文里：先跑一次 `bash sleep W` 再查，人看得见这一拍在等。
        -- 一句话就够（注入体有 300 字节的轻量约束），理由写在 M.WAIT_MAX 上面。
        local w = M.wait_sec(self.sec)
        local wait = w > 0 and string.format("先 sleep %d 秒再查。", w) or ""
        local ask
        if self.last == nil then
            ask = "这件事现在算完成了吗？自己动手重新确认真实状态（该查就查，别凭记忆猜），"
                .. "末行只写三者之一：\n"
                .. M.DONE .. "：<一句话结论> ／ " .. M.CONTINUE .. "：<新变化> ／ "
                .. M.GIVEUP .. "：<卡在哪>"
        else
            ask = "这件事现在算完成了吗？重新确认状态后末行三选一："
                .. M.DONE .. "／" .. M.CONTINUE .. "／" .. M.GIVEUP .. "：<一句话>"
        end
        -- 空串不占行：nag/wait 都是条件才有，硬 concat 会留个空行。
        -- wait 放在 ask 前面最后一句：指令要落在离动作最近的地方，否则模型读到后面就丢了。
        local rows, out = { head, last, nag, wait, ask }, {}
        for i = 1, #rows do
            if rows[i] ~= "" then out[#out + 1] = rows[i] end
        end
        return table.concat(out, "\n")
    end

    -- 收一轮结果。返回 "done"/"giveup"/"stall"/"limit"/"expired"/"continue"/"noanswer"。
    --
    -- **只有带标记的答复才算答复**：询问「完成了吗」必须得到明确回话才有下文。
    -- 没给标记（含 text 为 nil：这轮出错/被中断）= noanswer —— 不记账、不计停滞、不停止，
    -- 下一轮接着问。这条是刻意收紧的：把自由文本当结论会两头错，一是拿含糊话当「明确答复」
    -- 去判停滞，二是模型没看懂格式时被自己那些废话憋停，而它其实什么都没答。
    -- 唯一例外是轮次/时限两道硬闸——没答不能无限问下去。
    function self:result(text, now)
        now = now or os.time()
        local kind, verdict = M.judge(text)
        if kind == nil then
            self.noanswer = (self.noanswer or 0) + 1
            if self.on and self.rounds >= self.max_rounds then
                self:stop("limit", now); return "limit"
            end
            if self.on and self.until_ts and now >= self.until_ts then
                self:stop("expired", now); return "expired"
            end
            return "noanswer"
        end
        self.noanswer = 0
        verdict = trim(verdict or "")
        if verdict ~= "" then
            local fp = fingerprint(verdict)
            -- stall 记的是「当前这个结论连续出现过几轮」（含本轮）。
            -- 第一轮就是 1，所以「连续 3 轮一模一样」= stall 到 3 就停；
            -- 只有真的变了才归 1 —— 一变就清零的话，来回抖动永远数不出停滞。
            if self.last_fp and fp == self.last_fp then
                self.stall = self.stall + 1
            else
                self.stall = 1
            end
            self.last, self.last_fp, self.last_ts = verdict, fp, now
        end
        if kind == "done" then self:stop("done", now); return "done" end
        if kind == "giveup" then self:stop("giveup", now); return "giveup" end
        if self.on and self.stall >= self.stall_sec then
            self:stop("stall", now); return "stall"
        end
        if self.on and self.rounds >= self.max_rounds then
            self:stop("limit", now); return "limit"
        end
        if self.on and self.until_ts and now >= self.until_ts then
            self:stop("expired", now); return "expired"
        end
        return "continue"
    end

    -- 落盘快照：全是标量，恢复时不依赖任何进程态。
    function self:state(now)
        now = now or os.time()
        return {
            on = self.on == true, text = self.text, sec = self.sec,
            max_rounds = self.max_rounds, rounds = self.rounds, stall = self.stall,
            -- noanswer 也要落盘：重启后仍知道「问过几轮没答」，提示才接得上。
            noanswer = self.noanswer or 0,
            last = self.last, last_fp = self.last_fp, last_ts = self.last_ts,
            reason = self.reason, started = self.started,
            -- 字段名不能叫 until：那是 Lua 关键字，写出来直接语法错。
            left_sec = self.until_ts and math.max(0, self.until_ts - now) or nil,
            ts = now,
        }
    end

    -- 从快照恢复：开着的就接着数轮次、按剩下的时限继续。
    -- 快照缺失 / 已关闭 / 坏数据一律落到关闭态——脏状态绝不自己把监控跑起来。
    function self:restore(st, now)
        if type(st) ~= "table" or st.on ~= true then return self:stop(nil) end
        now = now or os.time()
        if type(st.sec) == "number" and st.sec >= 5 then self.sec = st.sec end
        if type(st.max_rounds) == "number" and st.max_rounds >= 1 then
            self.max_rounds = st.max_rounds
        end
        self.text = st.text
        self.rounds = tonumber(st.rounds) or 0
        self.stall = tonumber(st.stall) or 0
        self.noanswer = tonumber(st.noanswer) or 0
        self.last = st.last
        self.last_fp = st.last_fp
        self.last_ts = st.last_ts
        self.reason = st.reason
        self.started = st.started
        self.on = true
        self.next_at = now + self.sec
        self.until_ts = now + (tonumber(st.left_sec) or self.sec * self.max_rounds * 2)
        return self
    end

    return self
end

-- 停止原因 → 给人看的一句话。调用方只管 append，不用背 reason 表。
function M.describe(reason, m)
    local verdict = m and m.last and ("：" .. m.last) or ""
    if reason == "done" then return "监控结束（模型判定完成）" .. verdict end
    if reason == "giveup" then return "监控结束（模型说修不动，需要人）" .. verdict end
    if reason == "stall" then
        return string.format("监控停止（连续 %d 轮结论没变化，判为停滞）%s",
            (m and m.stall_sec) or M.STALL, verdict)
    end
    if reason == "limit" then
        return string.format("监控停止（轮次用完 %d/%d）%s",
            (m and m.rounds) or 0, (m and m.max_rounds) or 0, verdict)
    end
    if reason == "expired" then return "监控停止（到时限）" .. verdict end
    return "监控已停止"
end

return M
