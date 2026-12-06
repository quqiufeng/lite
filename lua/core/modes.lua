-- 模式开关的**名字表**：用户侧的 `#退出<模式>` 与模型侧的 `modes` 工具共用一套词，
-- 别在两边各写一份映射（写岔了就是「工具说关了、`#退出` 认不出来」）。
--
-- 这里只做纯逻辑（名字规范化 + 文案），**不动任何状态**：真正关的动作在 tui/loop.lua
-- 的 close_modes 里，因为它要碰 voice/watchdog/monitor/wxmode 四个只活在那儿的对象。
-- 分成两层是为了能单测：`tools/auto_unit.lua` 只认纯函数。
local M = {}

-- 顺序即 `all` 的关闭顺序，也是报错文案里的列举顺序。
M.NAMES = { "watchdog", "monitor", "wx", "voice" }

M.LABEL = {
    watchdog = "监工",
    monitor = "监控",
    wx = "微信",
    voice = "语音",
}

-- 别名：英文按工具风格（小写下划线），中文抄用户嘴上说的（可带/不带「模式」）。
local ALIAS = {
    watchdog = "watchdog", watch = "watchdog", 监工 = "watchdog", 监工模式 = "watchdog",
    monitor = "monitor", 监控 = "monitor", 监控模式 = "monitor",
    wx = "wx", wechat = "wx", 微信 = "wx", 微信模式 = "wx",
    voice = "voice", 语音 = "voice", 语音模式 = "voice",
}

local ALL_ALIAS = { ["all"] = true, ["*"] = true, ["全部"] = true, ["所有"] = true, ["都关"] = true }

local function trim(s)
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.label(name)
    return M.LABEL[name] or tostring(name)
end

-- 把工具参数（"wx" / "微信模式" / "watchdog,voice" / "all" / nil）规范化成名字表。
-- 返回 names（数组）或 nil + 错误文案；错误文案自己带可选值，模型不用再猜。
-- nil / 空串 = all：和输入框裸敲 `#退出` 一个意思（把开着的都收掉）。
function M.parse(spec)
    if spec == nil or spec == "" or (type(spec) == "table" and next(spec) == nil) then
        return { unpack(M.NAMES) }
    end
    local list = type(spec) == "table" and spec or { spec }
    local out, seen = {}, {}
    for _, raw in ipairs(list) do
        if type(raw) ~= "string" then
            return nil, "mode must be a string, one of: watchdog, monitor, wx, voice, all"
        end
        -- 顺带认逗号分隔（模型常写 "wx,voice"，省一次调用）
        for piece in (trim(raw) .. ","):gmatch("([^,]*),") do
            local key = trim(piece)
            if key ~= "" then
                local lower = key:lower()
                if ALL_ALIAS[lower] or ALL_ALIAS[key] then
                    for _, n in ipairs(M.NAMES) do
                        if not seen[n] then seen[n] = true; out[#out + 1] = n end
                    end
                else
                    local name = ALIAS[lower] or ALIAS[key]
                    if not name then
                        return nil, string.format("unknown mode %q; pick one of: watchdog(监工), "
                            .. "monitor(监控), wx(微信), voice(语音), or all", key)
                    end
                    if not seen[name] then seen[name] = true; out[#out + 1] = name end
                end
            end
        end
    end
    if #out == 0 then return { unpack(M.NAMES) } end
    return out
end

-- "监工、微信" —— 给人看的一行。空表返回空串。
function M.describe(names)
    local parts = {}
    for _, n in ipairs(names or {}) do parts[#parts + 1] = M.label(n) end
    return table.concat(parts, "、")
end

return M
