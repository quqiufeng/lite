-- 轨迹评测 runner：跑 evals/cases/*.lua，断言「工具选对了 / 参数对 / 没多调」，
-- 而不只是看最终答案对不对。答案对但乱调工具（该 read 却 bash、该省却连调五次）
-- 在 test.sh 里是看不见的 —— 那测的是函数，这测的是模型行为。
--
-- 为什么不进 tools/test.sh：这里要调真模型、花钱、天生 flaky。
-- 纪律：报 pass rate，不报单次成败；同类用例至少跑两遍再下结论。
--
-- 用法：
--   ./tools/evals.sh                  # 全跑
--   ./tools/evals.sh --filter read    # 名字含 read 的
--   ./tools/evals.sh --json           # 机器读
--   ./tools/evals.sh --repeat 2       # 每条跑两遍（稳定性）
local cjson = require("cjson")

local ROOT = os.getenv("LITE_ROOT") or "."
local RUN = ROOT .. "/tools/run.sh"
local CASES_DIR = ROOT .. "/evals/cases"

local function sh(cmd, timeout)
    local f = io.popen("timeout " .. (timeout or 300) .. " " .. cmd .. " 2>/dev/null", "r")
    if not f then return nil, "popen failed" end
    local out = f:read("*a") or ""
    local _, how, code = f:close()
    return out, nil, code
end

local function load_cases(filter)
    local names = {}
    local p = io.popen("ls " .. CASES_DIR .. "/*.lua 2>/dev/null")
    if p then
        for line in p:lines() do names[#names + 1] = line end
        p:close()
    end
    local cases = {}
    for _, path in ipairs(names) do
        local chunk = loadfile(path)
        if chunk then
            local ok, tbl = pcall(chunk)
            if ok and type(tbl) == "table" then
                for _, c in ipairs(tbl) do
                    if not filter or (c.name or ""):find(filter, 1, true) then
                        cases[#cases + 1] = c
                    end
                end
            else
                io.stderr:write("warn: " .. path .. " 加载失败: " .. tostring(tbl) .. "\n")
            end
        end
    end
    return cases
end

local function tool_list(tools)
    local t = {}
    for k in pairs(tools) do t[#t + 1] = k end
    table.sort(t)
    return #t > 0 and table.concat(t, ",") or "无"
end

-- 跑一条：返回 { ok, why, tools = {name→{argsJson}}, text, error }
-- --readonly：评测只读不记账，避开「同目录一个写实例」的 mem.lock，
-- 这样 lite 正开着也能跑 evals（仓库 cwd 上有活实例是常态）。
local function run_case(c)
    local prompt = (c.prompt or ""):gsub("'", "'\\''")
    local cmd = string.format("'%s' --readonly --once --json --max-turns %d '%s'",
        RUN, c.max_turns or 6, prompt)
    local out, err = sh(cmd, 300)
    if not out or out == "" then
        return { ok = false, why = "无输出（" .. tostring(err or "timeout/崩溃") .. "）" }
    end
    local tools, texts, errs = {}, {}, {}
    for line in out:gmatch("[^\r\n]+") do
        local ok, ev = pcall(cjson.decode, line)
        if ok and type(ev) == "table" then
            if ev.type == "tool_start" then
                tools[ev.name] = tools[ev.name] or {}
                tools[ev.name][#tools[ev.name] + 1] = cjson.encode(ev.args or {})
            elseif ev.type == "assistant" then
                texts[#texts + 1] = ev.content or ""
            elseif ev.type == "error" then
                errs[#errs + 1] = tostring(ev.error)
            end
        end
    end
    local text = table.concat(texts, "\n")
    local why = {}
    if #errs > 0 then why[#why + 1] = "error事件: " .. errs[1] end

    if c.expect_tools then
        for _, name in ipairs(c.expect_tools) do
            if not tools[name] then
                why[#why + 1] = "缺工具 " .. name .. "（实调: " .. tool_list(tools) .. "）"
            end
        end
    end
    if c.forbid_tools then
        for _, name in ipairs(c.forbid_tools) do
            if tools[name] then why[#why + 1] = "不该调 " .. name end
        end
    end
    if c.expect_args then
        for name, pat in pairs(c.expect_args) do
            local hit = false
            for _, aj in ipairs(tools[name] or {}) do
                if aj:find(pat) then hit = true break end
            end
            if not hit then why[#why + 1] = "参数不符 " .. name .. " ~ " .. pat end
        end
    end
    if c.expect_file then local f = io.open(ROOT .. "/" .. c.expect_file, "r"); if f then f:close() else why[#why + 1] = "缺文件 " .. c.expect_file end end
    if c.match and not text:find(c.match) then
        why[#why + 1] = "最终文本未命中 " .. c.match
    end

    return { ok = #why == 0, why = table.concat(why, "；"), tools = tools, text = text }
end

local json_out = false
local filter, repeat_n = nil, 1
local i = 1
while i <= #arg do
    local a = arg[i]
    if a == "--json" then json_out = true
    elseif a == "--filter" then filter = arg[i + 1]; i = i + 1
    elseif a == "--repeat" then repeat_n = tonumber(arg[i + 1]) or 1; i = i + 1
    end
    i = i + 1
end

local cases = load_cases(filter)
if #cases == 0 then
    io.stderr:write("没有用例（evals/cases/*.lua）\n")
    os.exit(2)
end

local results = {}
local pass, total = 0, 0
for _, c in ipairs(cases) do
    local runs = {}
    for r = 1, repeat_n do
        local res = run_case(c); if c.cleanup then os.remove((os.getenv("LITE_ROOT") or ".") .. "/" .. c.cleanup) end
        runs[#runs + 1] = res
        total = total + 1
        if res.ok then pass = pass + 1 end
        if not json_out then
            io.write(string.format("%s  %-32s %s\n",
                res.ok and "PASS" or "FAIL", c.name, res.ok and "" or res.why))
            io.flush()
        end
    end
    results[#results + 1] = { name = c.name, runs = runs }
end

local rate = total > 0 and (pass / total) or 0
if json_out then
    io.write(cjson.encode({ pass = pass, total = total, rate = rate, cases = results }), "\n")
else
    io.write(string.format("\n[evals] %d/%d pass (%.0f%%)\n", pass, total, rate * 100))
end
os.exit(pass == total and 0 or 1)
