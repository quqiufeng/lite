-- 用户侧的 `#wait`：和 wait 工具（core/tools.lua）**同一个语义、同一个算式**，
-- 唯一的区别是**谁发起的**。
--
--   wait 工具   模型在上下文里调 → 真阻塞一片（Proc），醒来是**工具结果**，模型自己判完成没有。
--   `#wait`     人敲这一行       → 只在 TUI 记一个到期时间，醒来是一条**用户消息**。
--
-- 所以两边共用三样东西，别在 TUI 里另写一份：`Tools.wait_sec` 的夹取（缺省
-- LITE_WAIT_SEC、上限 LITE_WAIT_MAX、夹了必须说出来）、`Tools:wait_result` 的回显
-- 形状（`已等 Ns 醒来。任务：… / 现在：…`）、以及 Esc 可中断。
--
-- 不落盘、不起子进程：只存 deadline，主循环每拍比一下 `os.time()`。这样退出/重启就
-- 自然没了，不会像微信守护那样在进程外留下还在跑的东西。
--
-- 纯逻辑、不碰 io/终端：tools/auto_unit.lua 直接单测。
local M = {}

-- 人只写 `#wait 300` 时，醒来那句得自带一件事可做，否则模型醒来只能回一句「嗯？」。
local DEFAULT_TASK = "（用户没写要盯什么，就是等一会儿）"
local DEFAULT_PROMPT = "接着刚才没做完的活干下去。"

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- `#wait` / `#wait 300` / `#wait 300 构建应该好了` / `＃wait 60` → spec，其它一律 nil。
--
-- 只认**整行以 `#wait` 开头**、且名字后面是边界的写法：`#waiting 中` / `#wait干嘛`
-- 不当命令（同 core/modes.lua 的 removed_input，不做子串匹配）。
-- 秒数只在紧跟的第一段数字上认；不写就是 LITE_WAIT_SEC。
function M.parse(text)
    if type(text) ~= "string" then return nil end
    local s = trim((text:gsub("＃", "#")))
    if s:sub(1, 1) ~= "#" then return nil end
    local body = trim(s:sub(2))
    if body:lower():sub(1, 4) ~= "wait" then return nil end
    local rest = body:sub(5)
    if rest ~= "" and not rest:match("^%s") then return nil end
    rest = trim(rest)

    -- 认**带符号**的数字：`#wait -3` 要夹到 1s 并说出来，不能被当成「等默认 300s、
    -- 任务是 -3」——那才是静默失效。顺手吃掉 `30s` / `30秒` 这种写法。
    local want, note
    local num = rest:match("^(%-?%d+)")
    if num then
        want = tonumber(num)
        local tail = rest:sub(#num + 1)
        tail = tail:sub(#tail:match("^(%s*)") + 1)
        if tail:sub(1, 3) == "秒" then
            tail = tail:sub(4)
        else
            -- ASCII 的 s 只在整词时当单位，免得把 `30 start` 的 start 吃掉。
            local c2 = tail:sub(2, 2)
            if (tail:sub(1, 1) == "s" or tail:sub(1, 1) == "S")
                and (c2 == "" or c2:match("%s")) then
                tail = tail:sub(2)
            end
        end
        note = trim(tail)
    else
        note = rest
    end

    -- 夹取交给 wait 工具那一份：两边算出不同的秒数就是「1:1」在骗人。
    local Tools = require("core.tools")
    local sec, clamped = Tools.wait_sec(want)
    if note == "" then note = nil end
    return {
        sec = sec,
        want = want,
        clamped = clamped,
        task = note or DEFAULT_TASK,
        prompt = note or DEFAULT_PROMPT,
    }
end

-- 状态栏那一格的剩余秒数（到点或没在等就是 nil，别让状态栏写 0s）。
function M.remain(spec, now)
    if not spec or not spec.deadline then return nil end
    local left = spec.deadline - (now or os.time())
    if left < 0 then left = 0 end
    return left
end

return M
