-- 底部状态栏：model / turn / cwd / memory / 状态。
local utf8 = require("tui.utf8")

local M = {}

local function short_cwd(cwd)
    local home = os.getenv("HOME")
    if home and home ~= "" and cwd:sub(1, #home) == home then
        cwd = "~" .. cwd:sub(#home + 1)
    end
    return cwd
end

function M.render(screen, y, w, ctx, info)
    info = info or {}
    local model = ctx.session.model or "?"
    local turn = ctx.session.turn or 0
    local cwd = short_cwd(ctx.session.cwd or ".")

    local status = info.status or ctx.view.status or "idle"
    if info.busy and status == "idle" then status = "thinking" end
    if info.spinner then status = info.spinner .. " " .. status end

    local left = string.format(" lite · %s · turn %d · %s ", model, turn, cwd)
    local mem = string.format(" mem:%d", info.mem or 0)
    -- plan 模式：只读。不显眼 = 模型被拦了用户还纳闷，所以大写放最前。
    if info.plan then mem = " PLAN" .. mem end
    -- 只读实例：所有写都被丢掉，不给红字就等于骗人（旧版这里有且仅有一行 stderr）。
    if info.readonly then mem = mem .. " RO!" end
    -- 不再显示 hit:N：每轮召回都刷数字，只增噪声（要看召回明细开 LITE_TUI_MEM_NOTICE=1）。
    -- 缓存命中率：唯一能说明"前缀是否稳定"的指标。低于 50% 说明每轮 prompt
    -- 都在整体位移，等于按 miss 价重付整段历史。
    local cache = ""
    if type(info.cache) == "number" then
        local pct = math.floor(info.cache * 100 + 0.5)
        if pct > 100 then pct = 100 end
        if pct < 0 then pct = 0 end
        cache = string.format(" cache:%d%%", pct)
    end
    -- 可复用前缀命中率：hit / min(上一轮 prompt, 本轮 prompt)。
    -- cache% 会被"相对上一轮新增的工具输出"稀释（一次大结果就能把 96% 拉到 50%），
    -- 这个不会。两个一起看：cache 低但 reuse 高 = 正常，两个都低 = 前缀真坏了。
    if type(info.reuse) == "number" then
        local pct = math.floor(info.reuse * 100 + 0.5)
        if pct > 100 then pct = 100 end
        if pct < 0 then pct = 0 end
        cache = cache .. string.format(" reuse:%d%%", pct)
    end
    local todo = ""
    local todos = info.todos
    if todos and #todos > 0 then
        local done = 0
        for _, it in ipairs(todos) do
            if it.status == "completed" then done = done + 1 end
        end
        todo = string.format(" todo:%d/%d", done, #todos)
    end
    -- 估算的 prompt token 占预算的比例：判断"离压缩还远不远"最直接的数字。
    -- 用真实 usage 校准过，不是纯字符估算。
    local ctxpct = ""
    local probe = info.ctxeng
    if type(probe) == "table" and probe.line and probe.line > 0 and probe.used then
        local p = math.floor(probe.used / probe.line * 100 + 0.5)
        if p > 999 then p = 999 end
        if p >= 60 then
            ctxpct = string.format(" ctx:%d%%", p)
        end
    end
    local queued = (info.queue or 0) > 0 and string.format(" queue:%d", info.queue) or ""
    -- 召回闸门账：注入/丢弃/跳过三数一起看，才知道「闸门在干活」还是「形同虚设」。
    -- 默认不显示——每轮都变的数字就是噪声（同 hit:N 的下场），要看得显式开。
    local recall = ""
    local rc = info.recall
    if os.getenv("LITE_TUI_RECALL_STAT") == "1" and type(rc) == "table"
        and (tonumber(rc.recall_calls) or 0) > 0 then
        recall = string.format(" rc:%d/%d/%d", rc.recall_injected or 0,
            rc.recall_dropped or 0, rc.recall_skipped or 0)
    end
    -- 微信模式：常驻轮询开着就常亮 WX，别让人猜「手机发的那句到底有没有人接」。
    local wx = info.wx and " WX" or ""
    local watch = ""
    if type(info.watchdog) == "number" then
        watch = string.format(" watch:%ds", info.watchdog)
    end
    -- 监控开着要常亮：它会在你离开后自己发消息，状态栏不说等于偷偷动。
    local mon = ""
    if type(info.monitor) == "string" and info.monitor ~= "" then
        mon = " " .. info.monitor
    end
    local right = mem .. cache .. ctxpct .. todo .. queued .. recall .. wx .. watch .. mon
        .. " · " .. status .. " "
    local lw, rw = utf8.width_str(left), utf8.width_str(right)
    if lw + rw + 1 > w then
        local keep = math.max(1, w - rw - 2)
        local cut, cw = {}, 0
        local i = 1
        while i <= #left and cw < keep do
            local ch, ni, cp = utf8.decode(left, i)
            if not ch then break end
            cut[#cut + 1] = ch
            cw = cw + utf8.width(ch, cp)
            i = ni
        end
        left = table.concat(cut)
        lw = cw
    end

    local gap = math.max(0, w - lw - rw)
    screen:line(y, left .. string.rep(" ", gap) .. right, "reverse", w)
end

return M
