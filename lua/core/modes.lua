-- 模式开关的**名字表**：用户侧的 `#退出`（一把全关）与模型侧的 `modes` 工具共用一套词，
-- 别在两边各写一份映射（写岔了就是「工具说关了、`#退出` 认不出来」）。
--
-- 这里只做纯逻辑（名字规范化 + 文案），**不动任何状态**：真正关的动作在 tui/loop.lua
-- 的 close_modes 里，因为它要碰 voice/wxmode 两个只活在那儿的对象。
-- 分成两层是为了能单测：`tools/auto_unit.lua` 只认纯函数。
local M = {}

-- 顺序即 `all` 的关闭顺序，也是报错文案里的列举顺序。
-- monitor(监控)、watchdog(监工) 都已删除（见下面 REMOVED）：两个都是定时注入器，
-- 「到点自问自答」「空闲就补发一句继续」——把节奏从人手里拿走，模型就只剩数拍子。
M.NAMES = { "wx", "voice" }

M.LABEL = {
    wx = "微信",
    voice = "语音",
}

-- 别名：英文按工具风格（小写下划线），中文抄用户嘴上说的（可带/不带「模式」）。
local ALIAS = {
    wx = "wx", wechat = "wx", 微信 = "wx", 微信模式 = "wx",
    voice = "voice", 语音 = "voice", 语音模式 = "voice",
}

-- 已经拆掉、但模型/人可能还照着旧记忆敲的名字。**刻意留着报错**而不是当未知词：
-- 命中要回一句「这个模式没了」，别让它猜成别的、或者干脆把一句话当普通聊天发出去
-- （`#监工模式 数100个数` 就是这么变成闲聊的）。两个都是定时注入器，一起删。
local GONE = " 模式已删除：定时催和完成判定都交回给人，模型自己判断该继续还是该收工。"
local REMOVED = {
    monitor = "monitor(监控)" .. GONE,
    监控 = "monitor(监控)" .. GONE,
    监控模式 = "monitor(监控)" .. GONE,
    watchdog = "watchdog(监工)" .. GONE,
    watch = "watchdog(监工)" .. GONE,
    监工 = "watchdog(监工)" .. GONE,
    监工模式 = "watchdog(监工)" .. GONE,
}

local ALL_ALIAS = { ["all"] = true, ["*"] = true, ["全部"] = true, ["所有"] = true, ["都关"] = true }

-- 放最前面：下面的 parse 也用它（写成后面的 `local function` 会拿到 nil 全局）。
local function trim(s)
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.label(name)
    return M.LABEL[name] or tostring(name)
end

-- 把工具参数（"wx" / "微信模式" / "wx,voice" / "all" / nil）规范化成名字表。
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
            return nil, "mode must be a string, one of: wx, voice, all"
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
                        local gone = REMOVED[lower] or REMOVED[key]
                        if gone then return nil, gone end
                        return nil, string.format("unknown mode %q; pick one of: "
                            .. "wx(微信), voice(语音), or all", key)
                    end
                    if not seen[name] then seen[name] = true; out[#out + 1] = name end
                end
            end
        end
    end
    if #out == 0 then return { unpack(M.NAMES) } end
    return out
end

-- 名字表按长度倒序：先试「监工模式」再试「监工」，否则短名把长名截成半截再判边界。
-- （`pairs` 的顺序不定，这里必须自己排，否则 `#监工模式` 能不能命中看运气。）
local REMOVED_KEYS = {}
for key in pairs(REMOVED) do REMOVED_KEYS[#REMOVED_KEYS + 1] = key end
table.sort(REMOVED_KEYS, function(a, b)
    if #a ~= #b then return #a > #b end
    return a < b
end)

-- 旧写法的关闭动词（`#退出监工` / `#关闭监控模式`）。只要这几个，别再往外扩。
local OFF_VERBS = { "退出", "终止", "关闭", "exit", "off" }

-- 名字后面允许紧跟的字符：行尾、空白、标点。**不做子串匹配**——`#检查 monitor 状态`
-- 和 `#看看 watch 日志` 是正常提问，吞成「模式已删除」等于把人的话吃掉。
local function is_boundary(s, i)
    if i > #s then return true end
    local c = s:sub(i, i)
    return c:match("^%s$") ~= nil or c:match("^[,%.。，、:：;；!！%?？%$/(（]$") ~= nil
end

-- 只认「整条命令以名字开头」，名字大小写不敏感（`#Watchdog` 也算）。
local function match_gone(s)
    if s == "" then return nil end
    local lower = s:lower()
    for _, key in ipairs(REMOVED_KEYS) do
        if lower:sub(1, #key) == key and is_boundary(s, #key + 1) then
            return REMOVED[key]
        end
    end
    return nil
end

-- 输入框这一行是不是在敲一个**已经删掉**的模式命令（`#监控 数100个数`、`#监工模式`、`#退出监工`）。
-- 命中就返回那段「已删除」文案，否则 nil。
-- 为什么要在 submit 里先拦：不拦它只会当成普通聊天发给模型，等于把旧监控的注入体
-- 原样塞回上下文——那正是这套东西坏掉的入口。放纯函数里是为了能单测（`--tui` 敲不出来）。
function M.removed_input(text)
    if type(text) ~= "string" then return nil end
    local s = trim((text:gsub("＃", "#")))
    if s:sub(1, 1) ~= "#" then return nil end       -- 不带 # 的是正文，不越界管
    local body = trim(s:sub(2))
    local hit = match_gone(body)
    if hit then return hit end
    for _, v in ipairs(OFF_VERBS) do
        if body:sub(1, #v):lower() == v then
            hit = match_gone(trim(body:sub(#v + 1)))
            if hit then return hit end
        end
    end
    return nil
end

-- "语音、微信" —— 给人看的一行。空表返回空串。
function M.describe(names)
    local parts = {}
    for _, n in ipairs(names or {}) do parts[#parts + 1] = M.label(n) end
    return table.concat(parts, "、")
end

return M
