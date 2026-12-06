-- wechat_watch 插件 — 在手机微信给「文件传输助手」发消息，本机 lite 轮询收到就执行。
-- 逻辑全在 helper/lib/wx_watch_daemon.lua（常驻）+ helper/lib/wx_watch.lua（纯逻辑），
-- 本文件只做进程账（拉起/收掉/看状态/单次试跑），不进 agent 自己的线程。
--
-- 为什么要常驻在**进程外**：轮询要反复截屏 + OCR（每轮 1~2s 阻塞）+ 用鼠标右键气泡，
-- 放在 agent 线程里会把每一轮对话都卡住。派发走 helper/call_master.lua：把提示词贴进主 lite
-- 的终端交给它自己跑（记忆可写、回执由它发），本进程在它干活期间不碰微信窗口。
--
-- 触发前缀（默认 "" = **全收**）：微信模式开着时，凡新发到「文件传输助手」的消息都当指令
-- 跑（每条都敲 #lite 太麻烦）。要收窄就 prefix="#lite"：只认 "#lite 帮我看看磁盘"，
-- 其余只记日志不执行。全收的代价讲清楚：那一刻起，你自己随手发到箱子的笔记/链接也会被
-- 当指令跑（回执只有 lite: 标记这一道闸）。**图片/文件/视频不处理**（用户定的：截图里的字、
-- 文件名都不是指令）：判据见 helper/lib/wx_watch.lua:is_media + 剪贴板信号
-- （图片右键「复制」出来是 image/png，没有文本）。
-- 「模式命令」不走通用外壳：#退出 / #微信模式 原样贴给主进程的 submit()（见
-- helper/lib/wx_watch_daemon.lua:dispatch 的 raw 分支），否则它只当普通任务交给模型。
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function root_of(env)
    local hd = (env and env.helper_dir) or "helper"
    local root = hd:gsub("/helper$", "")
    if root == hd then root = "." end
    return root, hd
end

local function state_dir()
    -- 权威规则只有一处：lua/tui/wxmode.lua:state_dir（TUI、单测、本插件、daemon 都认它）。
    -- 不一致就查不到同一个 daemon.pid —— 这边以为「没在跑」，那边说「已在跑」。
    local ok, WX = pcall(require, "tui.wxmode")
    if ok and type(WX) == "table" and WX.state_dir then return WX.state_dir() end
    -- 兜底（插件在 lite 之外被 require 时）：同样的路径形状，空串一律当没设
    local s = os.getenv("LITE_WX_STATE")
    if s and s ~= "" then return s end
    local data = os.getenv("XDG_DATA_HOME")
    if not data or data == "" then
        data = (os.getenv("HOME") or "/tmp") .. "/.local/share"
    end
    return data .. "/lite/wx-watch"
end

local function read_file(p)
    local f = io.open(p, "rb"); if not f then return nil end
    local s = f:read("*a"); f:close(); return s
end

local function alive(pid)
    if not pid or pid == "" then return false end
    local ok = os.execute("kill -0 " .. tonumber(pid) .. " 2>/dev/null")
    return ok == 0
end

local function pidfile() return state_dir() .. "/daemon.pid" end

local function pid()
    local s = read_file(pidfile())
    return s and (s:gsub("%s", "")) or nil
end

local function opts(a)
    local o = {}
    if a.interval then o[#o + 1] = "--interval " .. tonumber(a.interval) end
    if a.prefix ~= nil then o[#o + 1] = "--prefix " .. q(a.prefix) end
    if a.chat then o[#o + 1] = "--chat " .. q(a.chat) end
    if a.same_after then o[#o + 1] = "--same-after " .. tonumber(a.same_after) end
    if a.hide == false then o[#o + 1] = "--no-hide" end
    if a.no_raise then o[#o + 1] = "--no-raise" end
    return table.concat(o, " ")
end

local M = {}

M.schema = {
    name = "wechat_watch",
    description = "手机微信→本机执行：常驻轮询「文件传输助手」，新消息（默认全收，不必前缀）当指令跑（start/stop/status/once/tail）",
    parameters = {
        type = "object",
        properties = {
            action = { type = "string",
                enum = { "start", "stop", "status", "once", "tail", "tray" },
                description = "start=拉起常驻；stop=收掉；status=进程/日志；once=单轮试跑（默认只看不执行）；tail=看日志" },
            interval = { type = "integer", description = "轮询间隔秒，默认 10" },
            prefix = { type = "string", description = "触发前缀，默认空串=全收（发什么都执行）；给 #lite 则只认带前缀的" },
            chat = { type = "string", description = "目标会话名，默认 文件传输助手" },
            same_after = { type = "integer", description = "同一条文字多久之内不重复派发（秒），默认 60" },
            dispatch = { type = "boolean", description = "once：true=真的派发执行（默认只看不跑）" },
            dry_run = { type = "boolean", description = "start：true=只记录不执行（排错用）" },
            hide = { type = "boolean", description = "没新消息时是否最小化微信，默认 true；false=让它一直摊着" },
            no_raise = { type = "boolean", description = "true=不抢微信前台（窗口会遮挡，OCR 会读到别的窗口）" },
            lines = { type = "integer", description = "tail：日志行数，默认 40" },
        },
    },
}

function M.run(args, env)
    args = args or {}
    local action = args.action or "status"
    local root, hd = root_of(env)
    local lua = root .. "/tools/lite-lua"
    local daemon = hd .. "/lib/wx_watch_daemon.lua"
    local sd = state_dir()
    local logf = sd .. "/daemon.log"
    local cwd = (env and env.cwd) or os.getenv("PWD") or "."

    if not read_file(daemon) then
        return "error: 找不到 " .. daemon .. "（插件没装全？）"
    end

    if action == "start" then
        local p = pid()
        if alive(p) then
            return string.format("已在跑：pid %s（interval 见 %s）\n日志：%s", p, pidfile(), logf)
        end
        os.execute("mkdir -p " .. q(sd))
        local flags = opts(args)
        if args.dry_run then flags = flags .. " --dry-run" end
        local cmd = string.format(
            "cd %s && setsid nohup %s %s --cwd %s --state %s %s >> %s 2>&1 &",
            q(cwd), q(lua), q(daemon), q(cwd), q(sd), flags, q(logf))
        os.execute(cmd)
        for _ = 1, 30 do
            local np = pid()
            if alive(np) then
                return string.format("已启动：pid %s\n间隔 %ds · 前缀 %q · 会话 %s\n日志：%s",
                    np, tonumber(args.interval) or 10,
                    args.prefix ~= nil and args.prefix or "",
                    args.chat or "文件传输助手", logf)
            end
            os.execute("sleep 0.1")
        end
        local tail = read_file(logf) or ""
        return "error: 3s 内没等到 pidfile，日志尾巴：\n" .. tail:sub(-800)
    elseif action == "stop" then
        local p = pid()
        if not alive(p) then
            os.remove(pidfile())
            return "没在跑"
        end
        os.execute("kill -TERM " .. tonumber(p))
        for _ = 1, 50 do
            if not alive(p) then break end
            os.execute("sleep 0.1")
        end
        if alive(p) then os.execute("kill -KILL " .. tonumber(p)) end
        os.remove(pidfile())
        return "已停止（pid " .. tostring(p) .. "）"
    elseif action == "status" then
        local p = pid()
        local up = alive(p)
        local st = read_file(sd .. "/state.json")
        local last, npend = "", 0
        if st then
            local ok, t = pcall(function() return require("cjson").decode(st) end)
            if ok and type(t) == "table" then
                last = tostring(t.last or ""); npend = #(t.pending or {})
            end
        end
        local tail = read_file(logf) or ""
        local lns = {}
        for line in (tail .. "\n"):gmatch("(.-)\n") do lns[#lns + 1] = line end
        local from = math.max(1, #lns - (tonumber(args.lines) or 12) + 1)
        return table.concat({
            ("状态：%s%s"):format(up and "运行中" or "未运行", up and ("（pid " .. p .. "）") or ""),
            ("状态目录：%s"):format(sd),
            ("最近派发：%s · 待派发 %d 条"):format(last ~= "" and last or "（无）", npend),
            "最近日志：",
            table.concat(lns, "\n", from, #lns),
        }, "\n")
    elseif action == "tail" then
        local tail = read_file(logf) or ""
        local n = tonumber(args.lines) or 40
        local lns = {}
        for line in (tail .. "\n"):gmatch("(.-)\n") do lns[#lns + 1] = line end
        local from = math.max(1, #lns - n + 1)
        return table.concat(lns, "\n", from, #lns)
    elseif action == "tray" then
        -- 只测「托盘图标闪不闪」这一个判据：新消息到达时跑一次应该出 blink，
        -- 看完消息（图标静止）再跑应该出 idle。是守护进程设门前的独立验收口。
        local cmd = string.format("cd %s && %s %s %s 2>&1",
            q(cwd), q(lua), q(root_of(env) .. "/helper/lib/wx_tray.lua"),
            args.quiet and "--quiet" or "")
        local h = io.popen(cmd)
        if not h then return "error: 起不来 " .. lua end
        local out = h:read("*a") or ""
        h:close()
        return (out:gsub("%s+$", ""))
    elseif action == "once" then
        local flags = opts(args) .. " --once"
        if not args.dispatch then flags = flags .. " --dry-run" end
        local cmd = string.format("cd %s && %s %s --cwd %s --state %s %s 2>&1",
            q(cwd), q(lua), q(daemon), q(cwd), q(sd), flags)
        local h = io.popen(cmd)
        if not h then return "error: 起不来 " .. lua end
        local out = h:read("*a") or ""
        h:close()
        return out:sub(-4000)
    end
    return "error: unknown action " .. tostring(action)
end

return M
