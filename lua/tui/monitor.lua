-- 持续监控（monitor）：定时唤醒 + 自主判断 + 自动停。
--
-- 和监工模式（watchdog）的区别是**判据**，不是名字：
--   watchdog 的判据是「lite 空闲」——空闲不等于活没干完，所以它只能无脑发「继续」，
--            而且「做完了」这个信号它看不见，唯一出口是手动 #退出监工模式。
--   monitor  的判据是「模型自己说完成没完成」：每轮唤醒注入的是
--            「指令 + 上次结论 + 剩余轮次」，模型答完由 result() 解析末行标记决定
--            —— 完成 → stop；没完成 → 下一个 sleep。这就是「智能」的全部来源：
--            不靠外层猜，靠模型每轮自己重新判断。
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
-- 但不会平白无故打出这个带井号的标记。
M.DONE = "#监控结束"
M.GIVEUP = "#监控放弃"
M.CONTINUE = "#监控继续"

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

-- 从模型输出里取「末行标记 + 结论」。标记可能带冒号，也可能只有一行标记。
local function take_marker(text, marker)
    local i = (text or ""):find(marker, 1, true)
    if not i then return nil end
    local rest = text:sub(i + #marker)
    local line = rest:match("^[^\n]*") or ""
    line = trim(line:gsub("^[：:%s]+", ""))
    return line
end

-- 命令解析：`#监控 <指令> [--every 秒] [--rounds N]`；`#退出监控` 关。
-- 返回 { on = true, text = …, sec = …, rounds = … } / "on"（只给了 #监控，缺指令）
--    / "off" / nil（不是监控命令）。
function M.command(s)
    if type(s) ~= "string" then return nil end
    s = trim(s)
    if ModeCmd.is(s, { "监控" }) then return "off" end
    local head = "#监控"
    if s:sub(1, #head) ~= head then
        if s == "#monitor" then return "on" end
        return nil
    end
    local body = s:sub(#head + 1)
    local sec, rounds
    body = body:gsub("%-%-every%s+(%d+)", function(v) sec = tonumber(v); return " " end)
    body = body:gsub("%-%-rounds%s+(%d+)", function(v) rounds = tonumber(v); return " " end)
    body = trim(body)
    if body == "" then return "on" end
    -- 「#监控模式」不是监控命令：带「模式」的开关名留给别的模式用（监工/微信/语音），
    -- 这里吞掉会让人以为 #监控模式 能开监控，实际开的是「盯『模式』这两个字」。
    if body == "模式" then return nil end
    return { on = true, text = body, sec = sec, rounds = rounds }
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
    function self:tick(now, idle)
        if not self.on then return nil end
        now = now or os.time()
        if self.until_ts and now >= self.until_ts then
            self:stop("expired", now); return "stopped"
        end
        if self.rounds >= self.max_rounds then
            self:stop("limit", now); return "stopped"
        end
        if not idle then
            self.next_at = now + self.sec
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
        -- 空串不占行：nag 只在没答复时才有，硬 concat 会留个空行。
        local rows, out = { head, last, nag, ask }, {}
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
        local t = text or ""
        local done = take_marker(t, M.DONE)
        local giveup = take_marker(t, M.GIVEUP)
        local cont = take_marker(t, M.CONTINUE)
        if done == nil and giveup == nil and cont == nil then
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
        local verdict = trim(done or cont or giveup or "")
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
        if done ~= nil then self:stop("done", now); return "done" end
        if giveup ~= nil then self:stop("giveup", now); return "giveup" end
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
