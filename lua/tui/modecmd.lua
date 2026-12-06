-- 模式关闭命令：**只有一条** `#退出`（整行，裸敲），把此刻开着的模式全关掉。
--
-- 别再加变体：曾经有过共用动词表（退出/终止/关闭）和「#退出微信模式」这种带目标的写法，
-- 用户要记 N 个词、代码里三份 command() 各认一套，最后只有一条能用。模式名由状态栏
-- 和 `#退出` 的回复告诉人，不需要写进命令里。
--
-- 纯逻辑、不碰 io/终端：能在 tools/wx_watch_check.lua / tools/auto_unit.lua 里直接单测。
local M = {}

-- 唯一的关闭词。名字留给 wx_watch（手机侧）取，别在别处复制字面量。
M.OFF = { "退出" }

local function trim(s)
    if type(s) ~= "string" then return nil end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- "#退出" → "退出", ""；其它一律 nil（带模式名/带尾巴都不算命令）。
function M.off(s)
    s = trim(s)
    if not s or s:sub(1, 1) ~= "#" then return nil end
    for _, v in ipairs(M.OFF) do
        if s == "#" .. v then return v, "" end
    end
    return nil
end

-- 整行就是关闭命令：命中 true，否则 nil（不返回 false：调用方拿它当「是不是」用，
-- 单测也用 nil 判，混进 false 就得两套判据）。
function M.bare(s)
    return M.off(s) and true or nil
end

-- 同义（wx_watch 侧按「这行是不是模式命令」筛），保留名字免得两处判据分叉。
M.command = M.bare

return M
