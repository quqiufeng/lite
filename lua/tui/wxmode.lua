-- 微信模式：把「手机发消息 → 文件传输助手 → 本机 lite 执行」的常驻轮询挂到 TUI 上。
-- 真正的轮询在进程外（helper/lib/wx_watch_daemon.lua），这里只是开关 + 状态显示，
-- 免得用户在 TUI 里还要记得敲 `wechat_watch action=start`。
--
-- 与语音模式同一套纪律：命令识别是纯逻辑、不碰 io，
-- 所以能在 tools/wx_watch_check.lua 里直接单测；插件调用走注入的 exec，
-- 拿不到 tools 时降级成一句错误提示，不抛异常。
local M = {}

-- 开启写法。关闭不在这里：一条 `#退出` 归 tui/loop 统一处理（tui/modecmd.lua）。
M.ON_WORDS = { "#微信模式", "#wx", "#微信" }

-- 状态目录必须和插件（helper/wechat_watch.lua:state_dir）**逐字一致**：LITE_WX_STATE →
-- XDG_DATA_HOME → ~/.local/share，再拼 /lite/wx-watch。不一致就查不到同一个 daemon.pid，
-- 于是本文件以为「没在跑」，插件说「已在跑」，两边各说各话。
function M.state_dir()
    local s = os.getenv("LITE_WX_STATE")
    if s and s ~= "" then return s end
    local data = os.getenv("XDG_DATA_HOME")
    if not data or data == "" then
        data = (os.getenv("HOME") or "/tmp") .. "/.local/share"
    end
    return data .. "/lite/wx-watch"
end

function M.pidfile() return M.state_dir() .. "/daemon.pid" end

function M.alive(p)
    local n = tonumber(p)
    if not n then return false end
    return os.execute("kill -0 " .. n .. " 2>/dev/null") == 0
end

-- 整行是开启命令就返回 true，否则 nil（关闭一律走 `#退出`）。
function M.command(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    for _, w in ipairs(M.ON_WORDS) do
        if s == w then return true end
    end
    return nil
end

-- 插件输出 → 一行摘要（transcript 里贴整段太长：status 会带十几行日志）。
-- 出错原样透出：插件报错时截断等于把唯一线索砍了。
function M.head(res)
    local s = tostring(res or "")
    if s:match("^error") or s:match("^error:") then
        return s:gsub("%s+$", "")
    end
    local first = s:match("^[^\n]*") or ""
    return (first:gsub("%s+$", ""))
end

-- exec(name, args) -> 字符串（一般是 agent.tools:execute）。返回 { on, start, stop, status }。
-- state = 可选的 pidfile 路径覆盖（单测/非默认布局用；默认就是插件那一个）。
function M.new(exec, state)
    local self = { on = false, res = nil, interval = nil, state = state }
    self.exec = exec

    function self.pidfile() return self.state or M.pidfile() end

    local function call(args)
        if type(self.exec) ~= "function" then return "error: 没有可用的插件执行入口" end
        local ok, res = pcall(self.exec, "wechat_watch", args)
        if not ok then return "error: " .. tostring(res) end
        return tostring(res or "")
    end

    -- 返回 ok, 摘要。ok=false 只表示「没起来」，不影响已跑着的实例状态。
    function self:start(args)
        local a = { action = "start" }
        for k, v in pairs(args or {}) do a[k] = v end
        local res = call(a)
        self.res = res
        local ok = not res:match("^error")
        if ok then
            self.on = true
            if a.interval then self.interval = a.interval end
        end
        return ok, M.head(res)
    end

    -- 守护进程真在不在：pidfile + kill -0 才是权威判据。原来靠状态文本里找「运行中」四个字
    -- ——插件换措辞、或者 tail 出来的那段日志里恰好有这四个字，判断就跟着错：认活会去 kill
    -- 一个早没了的 pid，认死则把还跑着的轮询丢在外面（真踩过：关了模式轮询继续跑）。
    function self:running()
        local f = io.open(self:pidfile(), "r")
        if f then
            local p = (f:read("*l") or ""):gsub("%s", "")
            f:close()
            if p ~= "" then return M.alive(p) end
        end
        -- 没有 pidfile（手工用别的 LITE_WX_STATE 起的）：没证据才退回问插件
        return call({ action = "status" }):find("状态：运行中", 1, true) ~= nil
    end

    -- 关掉之后必须复核：插件杀的是 pidfile 里的 pid，pidfile 丢了/指向别的进程时
    -- 「已停止」是假话而进程还活着（真踩过：退出模式后轮询继续跑，状态栏也不亮 WX）。
    -- 所以 on 只跟着**复核结果**走，报错或还活着都保持 on=true，别亮假「已关」。
    function self:stop()
        local res = call({ action = "stop" })
        self.res = res
        if self:running() then
            self.on = true
            return M.head(res) .. "（复核仍在运行，需手工 kill pid）"
        end
        self.on = false
        return M.head(res)
    end

    function self:status()
        return call({ action = "status" })
    end

    return self
end

return M
