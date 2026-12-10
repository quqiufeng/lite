-- lite 单元测试：context / config / tools / provider parser / agent loop。
local root = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local ok, fail = 0, 0
local function check(cond, name)
    if cond then
        ok = ok + 1
    else
        fail = fail + 1
        print("FAIL " .. name)
    end
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- context
do
    local Context = require("context")
    local ctx = Context.new({ cwd = "/tmp", model = "deepseek-flash" })
    check(type(ctx.session) == "table" and type(ctx.view) == "table"
        and type(ctx.settings) == "table" and type(ctx.ui) == "table", "context slices")

    local seen = nil
    ctx:on("message", function(m) seen = m end)
    ctx:add_message({ role = "user", content = "hi" })
    check(#ctx.session.messages == 1 and seen and seen.content == "hi", "context message")
    check(ctx.ui.dirty == true, "context dirty")

    ctx:clear_dirty()
    check(ctx.ui.dirty == false, "context clear dirty")
    ctx:begin_turn()
    check(ctx.session.busy == true and ctx.view.status == "thinking", "context begin turn")
    ctx:end_turn()
    check(ctx.session.busy == false and ctx.view.status == "idle", "context end turn")
end

-- config
do
    local cfg = require("core.config").load({
        HOME = "/tmp",
        PWD = "/tmp",
        LITE_ENV_FILE = "/dev/null",
        DEEPSEEK_MODEL = "deepseek-flash-x",
    })
    check(cfg.model == "deepseek-flash-x", "config env override")
    check(cfg.max_turns == 256, "config default max_turns")
    -- 120000 是**整条请求**的字符预算（system + digest + 尾巴 + schema），
    -- 旧值 64000 只算消息，实际请求早就是 ~80k 字符，属于记漏了 fixed 成本。
    check(cfg.context_chars == 120000, "config default context chars")
    check(cfg.context_window == 64000 and cfg.reserve_tokens == 8192
        and cfg.max_output_tokens == 8192 and cfg.token_budget == 0,
        "config default token controls")
    check(cfg.max_retries == 2, "config max retries")
    check(cfg.approval == "auto", "config approval")
    check(cfg.plugins == true, "config plugins on by default")

    local cfg2 = require("core.config").load({
        HOME = "/tmp",
        PWD = "/tmp",
        LITE_ENV_FILE = "/dev/null",
        LITE_THINKING = "1",
        LITE_REASONING_EFFORT = "high",
    })
    check(cfg2.thinking == true and cfg2.reasoning_effort == "high", "config thinking")

    local cfg3 = require("core.config").load({
        HOME = "/tmp",
        PWD = "/tmp",
        LITE_ENV_FILE = "/dev/null",
        LITE_PLUGINS = "0",
    })
    check(cfg3.plugins == false, "config LITE_PLUGINS=0 disables plugins")
end

-- config .env
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local envf = dir .. "/.env"
    local f = io.open(envf, "w")
    f:write("DEEPSEEK_API_KEY=sk-test\n# comment\nDEEPSEEK_MODEL='m1'\n")
    f:close()

    local cfg = require("core.config").load({
        HOME = "/tmp", PWD = dir, LITE_ENV_FILE = envf,
    })
    check(cfg.api_key == "sk-test", "config dotenv key")
    check(cfg.model == "m1", "config dotenv quote")

    -- config.env：插件/helper 侧的单键查询（进程环境优先，缺失回退合并后的 .env）。
    -- 它是「key 不进 environ」的唯一出口：别用 setenv 冒充，`ps e` 能看到。
    local cfgmod = require("core.config")
    local fix = { HOME = "/tmp", PWD = dir, LITE_ENV_FILE = envf }
    check(cfgmod.env("DEEPSEEK_API_KEY", fix) == "sk-test", "config.env dotenv fallback")
    check(cfgmod.env("DEEPSEEK_MODEL", fix) == "m1", "config.env dotenv unquote")
    check(cfgmod.env("LITE_NO_SUCH_KEY_XYZ", fix) == nil, "config.env missing -> nil")
    fix.DEEPSEEK_MODEL = "envwin"
    check(cfgmod.env("DEEPSEEK_MODEL", fix) == "envwin", "config.env env over dotenv")

    local cfg2 = require("core.config").load({
        HOME = "/tmp", PWD = dir, LITE_ENV_FILE = envf, DEEPSEEK_MODEL = "override",
    })
    check(cfg2.model == "override", "config env over dotenv")
    os.execute("rm -rf " .. shq(dir))

    -- 向上查找父目录 .env
    local root = os.tmpname()
    os.remove(root)
    os.execute("mkdir -p " .. shq(root .. "/sub"))
    local upfile = io.open(root .. "/.env", "w")
    upfile:write("DEEPSEEK_API_KEY=sk-up\n")
    upfile:close()
    local up = require("core.config").load({ HOME = "/tmp", PWD = root .. "/sub" })
    check(up.api_key == "sk-up", "config dotenv parent")

    -- 全局 ~/.config/lite/.env
    local home = os.tmpname()
    os.remove(home)
    os.execute("mkdir -p " .. shq(home .. "/.config/lite"))
    local gfile = io.open(home .. "/.config/lite/.env", "w")
    gfile:write("DEEPSEEK_API_KEY=sk-global\n")
    gfile:close()
    local glob = require("core.config").load({ HOME = home, PWD = home })
    check(glob.api_key == "sk-global", "config dotenv global")

    -- 父级 .env 没有 key 时，应由全局 .env 补齐
    local hfile = io.open(home .. "/.env", "w")
    hfile:write("OTHER=1\n")
    hfile:close()
    local merged = require("core.config").load({ HOME = home, PWD = home })
    check(merged.api_key == "sk-global", "config dotenv merge")

    -- 只有 ~/.env（没有 ~/.config/lite/）：也得读到
    local h2 = os.tmpname()
    os.remove(h2)
    os.execute("mkdir -p " .. shq(h2))
    local h2f = io.open(h2 .. "/.env", "w")
    h2f:write("DEEPSEEK_API_KEY=sk-dotenv-home\n")
    h2f:close()
    local dotenv_home = require("core.config").load({ HOME = h2, PWD = "/" })
    check(dotenv_home.api_key == "sk-dotenv-home", "config dotenv ~/.env only")

    -- lite 专用那份压过通用的 ~/.env
    local h3 = os.tmpname()
    os.remove(h3)
    os.execute("mkdir -p " .. shq(h3 .. "/.config/lite"))
    local h3g = io.open(h3 .. "/.config/lite/.env", "w")
    h3g:write("DEEPSEEK_API_KEY=sk-lite-specific\n")
    h3g:close()
    local h3f = io.open(h3 .. "/.env", "w")
    h3f:write("DEEPSEEK_API_KEY=sk-generic\nOTHER=1\n")
    h3f:close()
    local prio = require("core.config").load({ HOME = h3, PWD = "/" })
    check(prio.api_key == "sk-lite-specific", "config dotenv ~/.config/lite wins over ~/.env")

    -- sudo：HOME 变成 /root 且进程环境被清，靠 SUDO_USER 找回发行用户那份
    local hroot = os.tmpname()
    os.remove(hroot)
    os.execute("mkdir -p " .. shq(hroot .. "/alice/.config/lite") .. " " .. shq(hroot .. "/bob"))
    local af = io.open(hroot .. "/alice/.config/lite/.env", "w")
    af:write("DEEPSEEK_API_KEY=sk-sudo-alice\n")
    af:close()
    local bf = io.open(hroot .. "/bob/.env", "w")
    bf:write("DEEPSEEK_API_KEY=sk-sudo-bob\n")
    bf:close()
    local nobody = require("core.config").load({ HOME = "/root", PWD = "/", LITE_HOME_ROOT = hroot })
    check(nobody.api_key == nil, "config dotenv no SUDO_USER = no leak")
    local su = require("core.config").load({
        HOME = "/root", PWD = "/", LITE_HOME_ROOT = hroot, SUDO_USER = "alice",
    })
    check(su.api_key == "sk-sudo-alice", "config dotenv SUDO_USER lite-specific")
    local su2 = require("core.config").load({
        HOME = "/root", PWD = "/", LITE_HOME_ROOT = hroot, SUDO_USER = "bob",
    })
    check(su2.api_key == "sk-sudo-bob", "config dotenv SUDO_USER ~/.env")
    -- 发行用户自己的 HOME 已经可读时不再重复加同一份（保留优先级不串）
    local su3 = require("core.config").load({
        HOME = hroot .. "/alice", PWD = "/", LITE_HOME_ROOT = hroot, SUDO_USER = "alice",
    })
    check(su3.api_key == "sk-sudo-alice", "config dotenv SUDO_USER same HOME")
    os.execute("rm -rf " .. shq(root) .. " " .. shq(home) .. " " .. shq(h2)
        .. " " .. shq(h3) .. " " .. shq(hroot))
end

-- prompt assembly
do
    local Prompt = require("core.prompt")
    local Context = require("context")
    local ctx = Context.new({ cwd = "/tmp", model = "m" })
    local tools = {
        { type = "function", ["function"] = { name = "bash", description = "run commands" } },
    }
    local sp = Prompt.system_prompt(ctx, { tools = tools })
    check(sp:find("You are lite", 1, true) ~= nil, "prompt preamble")
    check(sp:find("<tools>", 1, true) ~= nil
        and sp:find("bash", 1, true) ~= nil, "prompt tools")
    -- 工具描述已经在 API 的 tools 字段里逐字发了，system 里再抄一遍 = 纯重复，
    -- 还占着每个请求都要付的前缀 token。system 只留一张名字表。
    check(sp:find("- bash: run commands", 1, true) == nil, "prompt tools skips descriptions")
    check(sp:find("`tools` field", 1, true) ~= nil, "prompt tools points at the schema field")
    check(sp:find("<rules>", 1, true) ~= nil, "prompt rules")
    local sec = Prompt.sections(ctx, { tools = tools })
    check(#sec.tools < 400, "tools section stays a compact roster")
    -- 工具名单**不能**进 system：helper 增删一个插件就让这段字节变一次，
    -- 整段前缀缓存跟着作废。名字改由 runtime_block 播报（每轮末尾）。
    local other_tools = { { ["function"] = { name = "zzz_new_plugin" } } }
    local sec_a = Prompt.sections(ctx, { tools = tools })
    local sec_b = Prompt.sections(ctx, { tools = other_tools })
    check(sec_a.tools == sec_b.tools, "tools section is independent of the tool set")
    check(Prompt.system_prompt(ctx, { tools = tools })
        == Prompt.system_prompt(ctx, { tools = other_tools }),
        "system prompt is byte-identical after a helper changed the tool list")
    local rt_names = Prompt.runtime_block(ctx, { turn = 1, max_turns = 9, tools = other_tools })
    check(rt_names:find("zzz_new_plugin", 1, true) ~= nil,
        "runtime block names the tools of this process")
    check(#sec.rules < 1900, "rules section stays compact")
    -- RULES 里曾整段复述 <native> 的自造工具流程（一次请求付两遍）。
    check(sec.rules:find("lite_helper", 1, true) == nil, "rules do not repeat the native flow")
    check(sec.rules:find("ffi.load", 1, true) == nil and sec.rules:find("dist/lib", 1, true) == nil,
        "rules do not repeat the FFI packaging notes")
    check(sp:find("<native>", 1, true) ~= nil and sp:find("lite_helper", 1, true) ~= nil,
        "prompt native flow")
    check(sp:find("<memory>", 1, true) ~= nil, "prompt memory policy")
    check(sp:find("<cwd>", 1, true) ~= nil and sp:find("/tmp", 1, true) ~= nil, "prompt cwd")

    local idir = os.tmpname()
    os.remove(idir)
    os.execute("mkdir -p " .. shq(idir))
    local ifile = assert(io.open(idir .. "/AGENTS.md", "w"))
    ifile:write("PROJECT-MARKER\n")
    ifile:close()
    local ictx = Context.new({ cwd = idir, model = "m" })
    local full_sp = Prompt.system_prompt(ictx, { tools = tools })
    check(full_sp:find("PROJECT-MARKER", 1, true) ~= nil,
        "prompt includes project instructions")
    check(full_sp:find("current request overrides any older unfinished task", 1, true) ~= nil,
        "prompt gives the current request priority")
    check(full_sp:find("do not resume, verify, commit, or report it", 1, true) ~= nil,
        "prompt does not resume an older task")
    check(full_sp:find("read-only requests", 1, true) ~= nil,
        "prompt guards read-only work")
    check(full_sp:find("multiple parts or sources", 1, true) ~= nil,
        "prompt requires covering every requested part")
    check(full_sp:find("After git log", 1, true) ~= nil,
        "prompt requires summarizing git log")
    os.execute("rm -rf " .. shq(idir))

    -- instructions 查找顺序：cwd → 逐级向上到 / → $LITE_ROOT/AGENTS.md 兜底。
    -- 只查 cwd 一层是早期实现：在 lua/core 这类子目录里起 lite，或在家目录/serve
    -- 的 workdir 里起，规则静默全丢（不报错不提示），模型就按没有约定干活。
    local ffi = require("ffi")
    ffi.cdef[[int setenv(const char *name, const char *value, int overwrite);
              int unsetenv(const char *name);]]
    local real_getenv = os.getenv
    local function putenv(k, v)
        if v == nil then ffi.C.unsetenv(k) else ffi.C.setenv(k, v, 1) end
    end
    local base = os.tmpname()
    os.remove(base)
    os.execute("mkdir -p " .. shq(base .. "/proj/sub/deep") ..
        " " .. shq(base .. "/bare/deep") .. " " .. shq(base .. "/own"))
    local function put(path, body)
        local f = assert(io.open(path, "w"))
        f:write(body)
        f:close()
    end
    put(base .. "/proj/AGENTS.md", "PROJ-ROOT-MARKER\n")
    put(base .. "/own/AGENTS.md", "LITE-OWN-MARKER\n")

    local old_file, old_root, old_fb =
        real_getenv("LITE_INSTRUCTIONS_FILE"), real_getenv("LITE_ROOT"),
        real_getenv("LITE_INSTRUCTIONS_FALLBACK")
    putenv("LITE_INSTRUCTIONS_FILE", nil)
    putenv("LITE_ROOT", base .. "/own")
    -- test.sh 会带 LITE_INSTRUCTIONS_FALLBACK=0 进来（单测默认关兜底），先掀掉
    putenv("LITE_INSTRUCTIONS_FALLBACK", nil)

    -- 子目录里启动也要读到仓库根的 AGENTS.md（而且报出真正用的那个路径）
    local up = Prompt.project_context(base .. "/proj/sub/deep")
    check(up and up.content:find("PROJ-ROOT-MARKER", 1, true) ~= nil,
        "instructions walk up to the project root")
    check(up and up.path == base .. "/proj/AGENTS.md",
        "instructions report the file actually used")
    -- 项目自己的规则优先于 lite 自带的通用规则
    check(not (up and up.content:find("LITE-OWN-MARKER", 1, true)),
        "project instructions win over the bundled ones")
    -- 项目层没有 → 落到 lite 自带那份（家目录、serve workdir 就靠这条）
    local own = Prompt.project_context(base .. "/bare/deep")
    check(own and own.content:find("LITE-OWN-MARKER", 1, true) ~= nil,
        "instructions fall back to LITE_ROOT/AGENTS.md")
    -- 兜底可关：十几 KB 的通用规则在临时目录里是白付的前缀成本
    putenv("LITE_INSTRUCTIONS_FALLBACK", "0")
    check(Prompt.project_context(base .. "/bare/deep") == nil,
        "instructions fallback can be turned off")
    -- 显式 LITE_INSTRUCTIONS_FILE 最高优先，且 /dev/null 表示关掉
    putenv("LITE_INSTRUCTIONS_FALLBACK", nil)
    putenv("LITE_INSTRUCTIONS_FILE", "/dev/null")
    check(Prompt.project_context(base .. "/proj/sub/deep") == nil,
        "LITE_INSTRUCTIONS_FILE=/dev/null disables instructions")
    putenv("LITE_INSTRUCTIONS_FILE", base .. "/proj/AGENTS.md")
    local forced = Prompt.project_context(base .. "/bare/deep")
    check(forced and forced.content:find("PROJ-ROOT-MARKER", 1, true) ~= nil,
        "LITE_INSTRUCTIONS_FILE overrides the search")

    putenv("LITE_INSTRUCTIONS_FILE", old_file)
    putenv("LITE_ROOT", old_root)
    putenv("LITE_INSTRUCTIONS_FALLBACK", old_fb)
    os.execute("rm -rf " .. shq(base))

    -- system prompt 必须是稳定前缀：时间、轮次等易变内容每轮变一次，
    -- 前缀缓存就整条废掉（真实 API 实测命中率从 97% 掉到 71%）。
    -- 时钟改放每轮末尾的 <runtime> 块，system 里逐字节不许变。
    local real_date = os.date
    local clock = os.time()
    local function fake_clock(t)
        return function(fmt, when)
            if type(fmt) == "string" and fmt:find("%H", 1, true) then
                return real_date(fmt, when or t)
            end
            return real_date(fmt, when)
        end
    end
    os.date = fake_clock(clock)
    local sp_a = Prompt.system_prompt(ctx, { tools = tools })
    os.date = fake_clock(clock + 3600)
    local sp_b = Prompt.system_prompt(ctx, { tools = tools })
    os.date = real_date
    check(sp_a == sp_b, "prompt system is byte-stable across renders")
    check(sp_a:find("Current local date/time", 1, true) == nil,
        "prompt system keeps the clock out of the cached prefix")

    local rt = Prompt.runtime_block(ctx, { turn = 3, max_turns = 12 })
    check(rt:find("Current local date/time", 1, true) ~= nil,
        "runtime block carries the clock")

    -- meter：没有请求数就不该出声（新会话第一轮报「0 次请求」是噪声）；
    -- 有了就必须带上请求数 / token / 命中率——模型只有看见账单才会自己收敛。
    check(rt:find("Session meter", 1, true) == nil, "meter stays quiet before the first request")
    ctx.session.usage.requests = 12
    ctx.session.usage.prompt = 128432
    ctx.session.usage.completion = 4096
    ctx.session.usage.cache_hit = 100
    ctx.session.usage.cache_miss = 28
    local metered = Prompt.runtime_block(ctx, { turn = 3, max_turns = 12 })
    check(metered:find("Session meter: 12 request(s)", 1, true) ~= nil,
        "meter reports the request count")
    check(metered:find("132.5k tokens", 1, true) ~= nil,
        "meter sums prompt+completion and shortens it")
    check(metered:find("cache hit 78%", 1, true) ~= nil,
        "meter reports the cache hit ratio")
    check(metered:find("process up", 1, true) ~= nil, "meter reports the process uptime")
    check(rt:find("turn 3/12", 1, true) ~= nil, "runtime block carries loop budget")
    check(rt:find("9 turn", 1, true) ~= nil, "runtime block counts remaining turns")

    -- 上下文预算：同样是易变数字，只能放末尾，且必须能换算成 token。
    local bd = Prompt.budget_block(ctx, { used = 16000, budget = 64000, tok_per_char = 0.25 })
    check(bd:find("16000/64000", 1, true) ~= nil, "budget block shows used/budget chars")
    check(bd:find("(25%)", 1, true) ~= nil, "budget block shows percent used")
    check(bd:find("12000 tokens", 1, true) ~= nil, "budget block converts the remaining chars to tokens")
    check(Prompt.budget_block(ctx, { used = 68000, budget = 64000 }):find("over by 4000", 1, true) ~= nil,
        "budget block reports overshoot")
    check(Prompt.budget_block(ctx, {}) == "", "budget block is empty without numbers")

    local items = { { key = "/agent/knowledge/x", text = "LITE-42", score = 1 } }
    local block = Prompt.memory_block(items, { max_chars = 300 })
    check(block:find("LITE-42", 1, true) ~= nil, "prompt memory item")
    check(block:find("recall", 1, true) ~= nil, "prompt memory recall hint")
    check(sp:find("images may also come from temp dirs", 1, true) ~= nil, "prompt image rule")

    local msgs = {
        { role = "user", content = "previous question" },
        { role = "user", content = "what" },
    }
    local q = Prompt.recall_query("what", msgs)
    check(q:find("previous question", 1, true) ~= nil, "prompt recall query")
end

-- compact：历史摘要只能当背景，旧 user ack/pending 不能伪装成当前任务
do
    local Compact = require("core.compact")
    local c = Compact.new({ budget_chars = 8000 })
    local block = c:render("DIGEST-MARKER", {
        { role = "user", content = "ok" },
        { role = "user", content = "KEEP-CONSTRAINT" },
    })
    check(block:find("Historical context only", 1, true) ~= nil,
        "compact marks context historical")
    check(block:find("Historical user messages", 1, true) ~= nil,
        "compact labels kept user turns historical")
    check(block:find("KEEP-CONSTRAINT", 1, true) ~= nil,
        "compact keeps real user constraints")
    check(block:find("- ok", 1, true) == nil, "compact drops bare acknowledgements")
    check(Compact.is_bare_ack("ok。") and Compact.is_bare_ack("OK")
        and not Compact.is_bare_ack("push the fix"), "compact ack detection")

    local old = "<session_context>\n"
        .. "Earlier conversation was folded into this briefing. Details are still in local\n"
        .. "memory; call recall(query, limit) when you need the raw text again.\n\n"
        .. "## Goal\nG\n\n## Pending & next step\ncommit and push\n\n"
        .. "## User messages kept verbatim\n- ok\n- REAL-CONSTRAINT\n"
        .. "</session_context>"
    local upgraded = Compact.sanitize_block(old)
    check(upgraded:find("Historical context only", 1, true) ~= nil,
        "compact upgrades old checkpoint header")
    check(upgraded:find("## Pending & next step", 1, true) == nil,
        "compact drops stale pending section")
    check(upgraded:find("## User messages kept verbatim", 1, true) == nil,
        "compact drops stale verbatim-user section")
    check(upgraded:find("REAL-CONSTRAINT", 1, true) ~= nil,
        "compact keeps real historical user constraints")
    check(upgraded:find("## Goal", 1, true) ~= nil, "compact keeps digest sections")
    local clean_digest = Compact.sanitize_digest("## Goal\nG\n\n## Pending & next step\ncommit\n\n## Files\nF")
    check(clean_digest:find("## Pending & next step", 1, true) == nil
        and clean_digest:find("## Files", 1, true) ~= nil,
        "compact sanitizes stale digest pending")

    -- 重启只恢复最近消息时，旧 baseline 不能把新 user 消息截掉
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 4 })
    ctx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "user", content = "old question" },
        { role = "assistant", content = "old answer" },
        { role = "user", content = "CURRENT-REQUEST" },
    }
    local agent = Agent.new(ctx, { stream = function() end },
        { schemas = function() return {} end }, { append = function() end })
    agent._compact_state = {
        baseline = 999, digest = "DIGEST",
        block = "<session_context>\nHISTORY\n</session_context>",
    }
    local view = agent:view_messages()
    local saw_current = false
    for _, m in ipairs(view) do
        if m.role == "user" and m.content == "CURRENT-REQUEST" then saw_current = true end
    end
    check(saw_current, "compact baseline rebases after restart")

    -- 动态滑动窗口：从当前数组尾部按预算向前装，当前 user 永远保留
    ctx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "user", content = "OLD-" .. string.rep("x", 400) },
        { role = "assistant", content = "OLD-ANSWER-" .. string.rep("y", 400) },
        { role = "user", content = "CURRENT-REQUEST" },
    }
    agent._compact_state = {
        baseline = 1, digest = "DIGEST",
        block = "<session_context>\nHISTORY\n</session_context>",
    }
    local window = agent:view_messages({ budget = 220, reserve = 0 })
    local has_current, has_old = false, false
    for _, m in ipairs(window) do
        if m.role == "user" and m.content == "CURRENT-REQUEST" then has_current = true end
        if type(m.content) == "string" and m.content:find("OLD-", 1, true) then has_old = true end
    end
    check(has_current, "dynamic window always keeps the current user")
    check(not has_old, "dynamic window slides old messages out")

    -- 恢复窗口从 tool 结果中间开始时，不能把孤儿 tool 发给 API
    ctx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "tool", tool_call_id = "orphan", content = "orphan result" },
        { role = "user", content = "CURRENT-REQUEST" },
    }
    agent._compact_state = {
        baseline = 1, digest = "DIGEST",
        block = "<session_context>\nHISTORY\n</session_context>",
    }
    local repaired = agent:view_messages()
    local orphan, saw_user = false, false
    for _, m in ipairs(repaired) do
        if m.role == "tool" then orphan = true end
        if m.role == "user" and m.content == "CURRENT-REQUEST" then saw_user = true end
    end
    check(not orphan and saw_user, "compact view drops orphan leading tool messages")

    -- assistant 的多个 tool_calls 缺少任意一个 tool 结果时，整组丢弃
    ctx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "assistant", content = "", tool_calls = {
            { id = "a1", type = "function", ["function"] = { name = "bash", arguments = "{}" } },
            { id = "a2", type = "function", ["function"] = { name = "bash", arguments = "{}" } },
        } },
        { role = "tool", tool_call_id = "a1", content = "only one" },
        { role = "user", content = "CURRENT-REQUEST" },
    }
    local fixed = agent:view_messages()
    local bad_pair, current = false, false
    for _, m in ipairs(fixed) do
        if m.role == "tool" or (m.role == "assistant" and m.tool_calls) then bad_pair = true end
        if m.role == "user" and m.content == "CURRENT-REQUEST" then current = true end
    end
    check(not bad_pair and current, "compact view drops incomplete tool-call groups")

    -- 当前 turn 的 user 不能被尾部 tool 输出挤出动态窗口
    ctx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "user", content = "CURRENT-REQUEST" },
        { role = "assistant", content = "", tool_calls = {
            { id = "t1", type = "function", ["function"] = { name = "bash", arguments = "{}" } },
        } },
        { role = "tool", tool_call_id = "t1", content = string.rep("z", 400) },
    }
    agent._compact_state = {
        baseline = 1, digest = "DIGEST",
        block = "<session_context>\nHISTORY\n</session_context>",
    }
    local tool_view = agent:view_messages({ budget = 80, reserve = 0 })
    local kept_user = false
    for _, m in ipairs(tool_view) do
        if m.role == "user" and m.content == "CURRENT-REQUEST" then kept_user = true end
    end
    check(kept_user, "dynamic window keeps current turn user above tool output")

    -- compact anchor：重启后按消息内容找回 baseline，而不是信任旧下标
    local store = {}
    local mem = {
        get = function(_, _, key) return store[key] end,
        put = function(_, _, key, value) store[key] = value; return true end,
        TTL = { long = 1 },
    }
    local actx = Context.new({ cwd = "/tmp", max_turns = 4 })
    local old_messages = {
        { role = "system", content = "SYS" },
        { role = "user", content = "OLD-REQUEST" },
        { role = "assistant", content = "OLD-ANSWER" },
    }
    actx.session.messages = old_messages
    local anchor_agent = Agent.new(actx, { stream = function() end },
        { schemas = function() return {} end }, { append = function() end }, mem)
    anchor_agent:save_compact_state({
        baseline = 2, digest = "DIGEST",
        block = "<session_context>\nHISTORY\n</session_context>",
    })
    actx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "user", content = "OLD-REQUEST" },
        { role = "assistant", content = "OLD-ANSWER" },
        { role = "user", content = "NEW-REQUEST" },
    }
    check(anchor_agent:compact_state().baseline == 2, "compact anchor relocates baseline")
    actx.session.messages = {
        { role = "system", content = "SYS" },
        { role = "user", content = "NEW-REQUEST" },
    }
    check(anchor_agent:compact_state().baseline == 1, "missing compact anchor rebases to head")

    -- 压缩后仍超线 → 必须重建窗口，不能「再压一次」也不能交白卷。
    -- 复现的就是真机那一屏 `input 61795 leaves only 141`：摘要做完了、字面预算
    -- 看着还富裕（context_chars 200k），但 token 侧窗口装不下 ——
    -- shrink_hard 按 0.7 裁一刀发现「一条都不用丢」返回 nil，救场就此死掉。
    local function rebuild_fixture(window, reserve)
        local rctx = Context.new({
            cwd = "/tmp", max_turns = 4,
            context_chars = 200000, context_window = window,
            reserve_tokens = reserve, model = "deepseek-flash",
        })
        local msgs = { { role = "system", content = "SYS" } }
        for i = 1, 20 do
            msgs[#msgs + 1] = { role = "user", content = ("Q%02d-"):format(i) .. string.rep("q", 2000) }
            msgs[#msgs + 1] = { role = "assistant", content = ("A%02d-"):format(i) .. string.rep("a", 2000) }
        end
        msgs[#msgs + 1] = { role = "user", content = "REBUILD-CURRENT" }
        rctx.session.messages = msgs
        -- 校准 chars→tokens 比：0.5（真机 DeepSeek 量级），否则 request_fits 无从判断。
        rctx.session.usage.last = { prompt = 40000 }
        local a = Agent.new(rctx, { stream = function() end, MIN_OUT = 1024 },
            { schemas = function() return {} end }, { append = function() end })
        a._last_request_chars = 80000
        a._compact_state = nil
        return a, rctx
    end

    local Compact = require("core.compact")
    local ra, rctx = rebuild_fixture(40000, 8192)
    local before_chars = 0
    for _, m in ipairs(rctx.session.messages) do
        if type(m.content) == "string" then before_chars = before_chars + #m.content end
    end
    check(not ra:request_fits(before_chars, 0), "rebuild fixture starts over the line")
    check(ra:shrink_hard(0.7) == nil, "shrink_hard gives up when nothing may be dropped")
    local rbuilt, rinfo = ra:rebuild_window(0.7)
    check(rbuilt ~= nil, "rebuild_window builds a request when packing is over the line")
    local rkept_user, rkept_chars, rkept_old = false, 0, false
    for _, m in ipairs(rbuilt or {}) do
        if type(m.content) == "string" then
            rkept_chars = rkept_chars + #m.content
            if m.content == "REBUILD-CURRENT" then rkept_user = true end
            if m.content:find("Q01-", 1, true) then rkept_old = true end
        end
    end
    check(rkept_user, "rebuild keeps the current user")
    check(not rkept_old, "rebuild drops the oldest history")
    check(rkept_chars < before_chars, "rebuild shrinks the request")
    check(ra:request_fits(rkept_chars), "rebuilt request fits the token window")
    check(rinfo and rinfo.total == Compact.total(rbuilt), "rebuild reports what it kept")

    -- 更狠的窗口：60% 仍装不下 → 必须逐档减半，而不是原样发出去再撞墙。
    local ta = rebuild_fixture(12000, 512)
    local tbuilt, tinfo = ta:rebuild_window(0.6)
    check(tbuilt ~= nil and tinfo and tinfo.factor < 1,
        "rebuild halves the target until the request fits")
    local tchars = 0
    for _, m in ipairs(tbuilt or {}) do
        if type(m.content) == "string" then tchars = tchars + #m.content end
    end
    check(ta:request_fits(tchars), "halved rebuild fits the token window")
end

-- tools
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })
    local encoded_schemas = require("cjson").encode(t:schemas())
    check(not encoded_schemas:find('"required":{}', 1, true),
        "tool schemas omit empty required objects")
    -- wait：sleep 归一化（缺省/夹上限/下限）+ 醒来的回显 + 参数缺失报错
    check(select(1, t.wait_sec(nil)) == Tools.WAIT_SEC, "wait sec defaults")
    local clamped_sec, was_clamped = t.wait_sec(Tools.WAIT_MAX + 1)
    check(clamped_sec == Tools.WAIT_MAX and was_clamped == true,
        "wait sec clamps to max and says so")
    local low_sec, low_clamped = t.wait_sec(0)
    check(low_sec == 1 and low_clamped == true, "wait sec floors at 1")
    check(select(1, t.wait_sec("abc")) == Tools.WAIT_SEC, "wait sec ignores junk")
    local wres = t:wait_result(300, { task = "检查构建", prompt = "没完就再 wait" }, false)
    check(wres:find("已等 300s", 1, true) ~= nil, "wait result reports elapsed")
    check(wres:find("检查构建", 1, true) ~= nil, "wait result echoes task")
    check(wres:find("没完就再 wait", 1, true) ~= nil, "wait result echoes prompt")
    check(t:wait_result(600, { task = "x", prompt = "y", sleep = 9999 }, true)
        :find("被夹到上限", 1, true) ~= nil, "wait result explains clamping")
    check(t:execute("wait", { prompt = "p" }):find("error: wait needs task", 1, true) ~= nil,
        "wait rejects missing task")
    check(t:execute("wait", { task = "t" }):find("error: wait needs prompt", 1, true) ~= nil,
        "wait rejects missing prompt")
    -- 同步通道真等一次（1s，别在回归里睡 300s）
    local woke = t:execute("wait", { sleep = 1, task = "t", prompt = "p" })
    check(woke:find("已等 1s", 1, true) ~= nil, "wait sync path sleeps and echoes")
    -- 唤醒文案的 tag 只换标签形状不变：`wait` 是工具结果，`#wait` 是用户消息
    check(t:wait_result(1, { task = "t", prompt = "p" }, false, "#wait")
        :find("[#wait] 已等 1s", 1, true) ~= nil, "wait result tags user-side wake")

    -- 用户侧 `#wait`（tui/waitcmd.lua）：跟 wait 工具同一套秒数与回显，只是发起点是人。
    local WaitCmd = require("tui.waitcmd")
    local bare = WaitCmd.parse("#wait")
    check(bare and bare.sec == Tools.WAIT_SEC, "#wait defaults to LITE_WAIT_SEC")
    check(bare and bare.task ~= "" and bare.prompt ~= "",
        "#wait bare still hands back a doable line")
    local w2 = WaitCmd.parse("#wait 120 构建应该好了")
    check(w2 and w2.sec == 120, "#wait reads explicit seconds")
    check(w2 and w2.prompt == "构建应该好了", "#wait carries the note as the wake prompt")
    check(WaitCmd.parse("＃wait 5").sec == 5, "#wait accepts fullwidth hash")
    check(WaitCmd.parse("#wait " .. (Tools.WAIT_MAX + 1)).clamped == true,
        "#wait clamps to LITE_WAIT_MAX and says so")
    check(WaitCmd.parse("#wait 0").sec == 1, "#wait floors at 1s")
    -- 负数也得进夹取：当成正文就是「等默认 300s、任务是 -3」的静默失效
    local neg = WaitCmd.parse("#wait -3 看编译")
    check(neg and neg.sec == 1 and neg.clamped == true and neg.task == "看编译",
        "#wait treats a signed number as seconds")
    -- 夹取回显说的是真被夹的那一头（工具用 args.sleep、`#wait` 用 args.want）
    check(t:wait_result(1, { task = "t", prompt = "p", want = 0 }, true, "#wait")
        :find("按下限", 1, true) ~= nil, "wait result explains floor clamping")
    check(t:wait_result(600, { task = "t", prompt = "p" }, true, "#wait")
        :find("被夹到上限 600s", 1, true) ~= nil, "wait result explains ceiling without args.sleep")
    -- 单位后缀：`30s` / `30 秒` 都不吃正文
    check(WaitCmd.parse("#wait 30s 好了").task == "好了", "#wait accepts the s suffix")
    check(WaitCmd.parse("#wait 30 秒后看").sec == 30, "#wait accepts the 秒 suffix")
    check(WaitCmd.parse("#wait 30 start").task == "start", "#wait keeps words starting with s")
    check(WaitCmd.parse("#wait abc").sec == Tools.WAIT_SEC, "#wait ignores a non-numeric first word")
    check(WaitCmd.parse("#waiting 5") == nil, "#wait needs a word boundary")
    check(WaitCmd.parse("#等 5") == nil, "#wait is the only spelling")
    check(WaitCmd.parse("wait 5") == nil, "#wait needs the hash")
    check(WaitCmd.parse("请 #wait 5") == nil, "#wait only at line start")
    check(WaitCmd.parse("") == nil and WaitCmd.parse(nil) == nil, "#wait rejects junk")
    local spec5 = WaitCmd.parse("#wait 5")
    spec5.deadline = os.time() + 5
    local left = WaitCmd.remain(spec5)
    check(left and left <= 5 and left >= 4, "#wait status bar counts down")
    check(WaitCmd.remain(nil) == nil, "#wait shows nothing when idle")

    local okw = t:execute("write", { path = "a.txt", content = "hello\nworld\n" })
    check(okw:find("wrote", 1, true) ~= nil, "tools write")
    -- append=true：长文档分段落盘（第一次 write，之后 append）
    local okap = t:execute("write", { path = "a.txt", content = "tail\n", append = true })
    check(okap:find("appended", 1, true) ~= nil, "tools write append")
    check(t:execute("read", { path = "a.txt" }):find("tail", 1, true) ~= nil,
        "tools write append keeps old content")
    local r = t:execute("read", { path = "a.txt" })
    check(r:find("hello", 1, true) ~= nil, "tools read")
    local e = t:execute("edit", { path = "a.txt", old = "world", new = "lite" })
    check(e:find("edited", 1, true) ~= nil, "tools edit")
    local di = e:find("diff --git ", 1, true)
    check(di ~= nil, "tools edit diff")
    if di then
        local D = require("tui.diff")
        local ef = D.parse(e:sub(di))
        check(#ef == 1 and ef[1].path == "a.txt", "tools edit diff parse")
        check(ef[1].additions == 1 and ef[1].deletions == 1, "tools edit diff counts")
    end
    check(t:execute("read", { path = "a.txt" }):find("lite", 1, true) ~= nil, "tools edit read")
    -- edit 边界：缺 new 不许静默删块（一次参数名写错就把整块清空）、多行替换、
    -- CRLF 兜底、失配给行号线索、tmp+rename 不改文件 mode。
    local function slurp(p)
        local f = io.open(dir .. "/" .. p, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end
    local mn = t:execute("edit", { path = "a.txt", old = "lite" })
    check(mn:find("missing `new`", 1, true) ~= nil, "tools edit missing new rejected")
    check(slurp("a.txt") == "hello\nlite\ntail\n", "tools edit missing new leaves file alone")
    t:execute("write", { path = "m.txt", content = "l1\nl2\nl3\n" })
    local mle = t:execute("edit", { path = "m.txt", old = "l1\nl2", new = "x1\nx2\nx3" })
    check(mle:find("edited", 1, true) ~= nil, "tools edit multiline")
    check(slurp("m.txt") == "x1\nx2\nx3\nl3\n", "tools edit multiline applied")
    t:execute("write", { path = "crlf.txt", content = "w1\r\nw2\r\nw3\r\n" })
    local ce = t:execute("edit", { path = "crlf.txt", old = "w1\nw2", new = "A\nB" })
    check(ce:find("matched CRLF", 1, true) ~= nil, "tools edit crlf fallback")
    check(slurp("crlf.txt") == "A\r\nB\r\nw3\r\n", "tools edit crlf keeps line endings")
    local near = t:execute("edit", { path = "m.txt", old = "x1\nzzz", new = "q" })
    check(near:find("nearest line 1", 1, true) ~= nil, "tools edit near-miss hint")
    t:execute("write", { path = "run.sh", content = "#!/bin/sh\necho hi\n" })
    os.execute("chmod 755 " .. shq(dir .. "/run.sh"))
    t:execute("edit", { path = "run.sh", old = "hi", new = "HI" })
    local st = io.popen("stat -c %a " .. shq(dir .. "/run.sh"))
    check(st:read("*l") == "755", "tools edit keeps file mode")
    st:close()
    check(slurp("run.sh") == "#!/bin/sh\necho HI\n", "tools edit script content")
    check(not t:execute("edit", { path = "run.sh", old = "HI", new = "" })
        :find(".lite-tmp", 1, true), "tools edit leaves no tmp file")
    check(slurp("run.sh.lite-tmp") == nil, "tools edit tmp cleaned up")
    check(t:execute("bash", { command = "printf hi" }) == "hi", "tools bash")
    check(t:execute("bash", { command = "luajit -e 'print(6*7)'" }):find("42", 1, true) ~= nil,
        "tools bundled luajit")
    local abs, err = t:resolve("../escape")
    check(abs == nil and err ~= nil, "tools path escape")
    os.execute("rm -rf " .. shq(dir))
end

-- tools read: text / directory / image / binary
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir .. "/sub"))
    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })

    local f = assert(io.open(dir .. "/t.txt", "wb"))
    f:write("a\nb\n")
    f:close()
    local read_desc
    for _, s in ipairs(t:schemas()) do
        if s["function"].name == "read" then read_desc = s["function"].description end
    end
    check(read_desc and read_desc:find("image", 1, true) ~= nil,
        "tools read image schema")

    local txt = t:read("t.txt")
    check(txt:find("1: a", 1, true) ~= nil and txt:find("2: b", 1, true) ~= nil,
        "tools read lines")

    local list = t:read(".")
    check(list:find("sub/", 1, true) ~= nil and list:find("t.txt", 1, true) ~= nil,
        "tools read directory")

    local png = string.char(0x89) .. "PNG\r\n" .. string.char(26) .. "\n" .. "image-bytes"
    local pf = assert(io.open(dir .. "/img.png", "wb"))
    pf:write(png)
    pf:close()
    local img = t:read("img.png")
    check(img:find("Image read successfully", 1, true) ~= nil, "tools read image")
    local att = t:take_attachment()
    check(att and att.mime == "image/png" and #att.data > 0, "tools read image attachment")

    local bf = assert(io.open(dir .. "/bin.dat", "wb"))
    bf:write(string.char(0, 1, 2, 3))
    bf:close()
    check(t:read("bin.dat"):find("binary file", 1, true) ~= nil, "tools read binary")

    os.execute("rm -rf " .. shq(dir))
end

-- async proc
do
    local Proc = require("core.proc")
    local p, perr = Proc.new("echo hi; sleep 0.1", { timeout = 5 })
    check(p ~= nil, "proc start: " .. tostring(perr))
    if p then
        local out
        for _ = 1, 100 do
            local done, o = p:poll()
            out = o
            if done then break end
            os.execute("sleep 0.05")
        end
        check(out:find("hi", 1, true) ~= nil, "proc output")
        check(p.exit_code == 0, "proc exit")
    end

    local q = assert(Proc.new("sleep 5", { timeout = 5 }))
    os.execute("sleep 0.05")
    local cancelled = q:cancel()
    check(cancelled:find("cancelled", 1, true) ~= nil, "proc cancel")
end

-- proc alive：只读探活（/health 用），不许吃掉 poll 需要的状态
do
    local Proc = require("core.proc")
    local p = assert(Proc.new("sleep 5", { timeout = 30 }))
    os.execute("sleep 0.05")
    check(p:alive() == true, "proc alive: running shell")
    check(p.done == false, "proc alive: must not mark done")
    local out0 = p:output()
    p:alive()
    check(p:output() == out0, "proc alive: must not consume output")
    local done, o = p:poll()
    check(done == false, "proc alive: poll still sees live proc, got " .. tostring(done))
    p:cancel()

    -- 正常退出：status 文件落盘 → alive 立刻 false
    local r = assert(Proc.new("true", { timeout = 30 }))
    local exited
    for _ = 1, 100 do
        if not r:alive() then exited = true break end
        os.execute("sleep 0.05")
    end
    check(exited == true, "proc alive: finished shell reported dead")
    r:poll()

    -- 被信号杀：不写 status，只能靠 pid 判断
    local k = assert(Proc.new("sleep 30", { timeout = 60 }))
    os.execute("sleep 0.05")
    check(k:alive() == true, "proc alive: killed-case running")
    os.execute("kill -9 " .. tostring(k.pid) .. " 2>/dev/null")
    -- 被杀后有一小段僵尸窗口：kill(pid,0) 对僵尸仍返回成功，等 init 收尸。
    -- 所以探活是「尽快」而不是「瞬时」，别把固定 sleep 当断言。
    local gone
    for _ = 1, 100 do
        if not k:alive() then gone = true break end
        os.execute("sleep 0.05")
    end
    check(gone == true, "proc alive: killed shell reported dead")
    k:cancel()
end

-- tools sandbox / symlink escape
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local outside = os.tmpname()
    os.remove(outside)
    os.execute("mkdir -p " .. shq(outside))

    local Tools = require("core.tools")
    local Sandbox = require("core.sandbox")
    local t = Tools.new({ cwd = dir })

    local ap, aerr = t:start_bash("echo async")
    check(ap ~= nil, "tools start_bash: " .. tostring(aerr))
    if ap then
        local out
        for _ = 1, 100 do
            local done, o = ap:poll()
            out = o
            if done then break end
            os.execute("sleep 0.05")
        end
        check(out:find("async", 1, true) ~= nil, "tools start_bash output")
    end

    os.execute("ln -s " .. shq(outside) .. " " .. shq(dir .. "/link"))
    local abs, err = t:resolve("link/x")
    check(abs == nil and err ~= nil, "tools symlink escape")
    local blocked = t:execute("write", { path = "link/x", content = "bad" })
    check(blocked:find("error", 1, true) ~= nil, "tools symlink write blocked")

    -- bwrap 装了但跑不起来（禁非特权 user namespace / 容器）时必须报 false：
    -- 只看 `command -v` 会判「可用」却让每条命令在 bwrap 里炸（slave 实测踩到）。
    local fakebin = os.tmpname()
    os.remove(fakebin)
    os.execute("mkdir -p " .. shq(fakebin))
    local bf = io.open(fakebin .. "/bwrap", "w")
    if bf then
        bf:write("#!/bin/sh\nexit 1\n")
        bf:close()
        os.execute("chmod +x " .. shq(fakebin .. "/bwrap"))
        local script = 'local S = require("core.sandbox") '
            .. 'io.write(tostring(S.available()), " ", tostring(S.reason()))'
        local h = io.popen("PATH=" .. fakebin .. ":$PATH "
            .. shq(root .. "/tools/lite-lua") .. " -e " .. shq(script) .. " 2>/dev/null")
        local line = h and h:read("*l") or ""
        if h then h:close() end
        check(line:match("^false ") ~= nil, "tools sandbox: unusable bwrap reports false")
        check(line:find("namespace", 1, true) ~= nil, "tools sandbox: reason names the cause")
    end
    os.execute("rm -rf " .. shq(fakebin))

    if Sandbox.available() then
        local st = Tools.new({ cwd = dir, sandbox = true })
        local out = st:execute("bash", { command = "echo hi > in.txt; pwd" })
        check(out:find(dir, 1, true) ~= nil, "tools sandbox pwd")
        local f = io.open(dir .. "/in.txt", "r")
        check(f ~= nil, "tools sandbox inside write")
        if f then f:close() end

        local marker = outside .. "/escaped"
        st:execute("bash", { command = "echo x > " .. shq(marker) })
        local ef = io.open(marker, "r")
        check(ef == nil, "tools sandbox outside write")
        if ef then ef:close() end
    end

    os.execute("rm -rf " .. shq(dir) .. " " .. shq(outside))
end

-- todo tool + persistence
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))

    local Context = require("context")
    local Tools = require("core.tools")
    local Memory = require("core.memory")

    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local ctx = Context.new({ cwd = dir })
    local t = Tools.new({ cwd = dir, ctx = ctx, memory = mem })
    local out = t:execute("todo", {
        items = {
            { content = "step 1", status = "in_progress" },
            { content = "step 2", status = "completed" },
            { content = "bad", status = "bogus" },
        },
    })
    check(out:find("1/3", 1, true) ~= nil, "todo summary")
    check(#ctx.session.todos == 3 and ctx.session.todos[3].status == "pending", "todo normalize")
    mem:close()

    local mem2 = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local ctx2 = Context.new({ cwd = dir })
    ctx2.session.id = ctx.session.id
    Tools.new({ cwd = dir, ctx = ctx2, memory = mem2 })
    check(#ctx2.session.todos == 3 and ctx2.session.todos[1].content == "step 1",
        "todo persisted")
    mem2:close()
    os.execute("rm -rf " .. shq(dir))
end

-- provider SSE parser
do
    local cjson = require("cjson")
    local P = require("core.provider")
    local p = P.new_parser()
    local function chunk(obj) return "data: " .. cjson.encode(obj) .. "\n\n" end
    P.feed(p, chunk({ choices = { { delta = { content = "Hel" } } } }))
    -- 新版 API 思考阶段 content 可能为 null；应忽略而不是崩溃。
    P.feed(p, chunk({ choices = { { delta = {
        content = cjson.null, reasoning_content = "thinking...",
    } } } }))
    P.feed(p, chunk({ choices = { { delta = { content = "lo" } } } }))
    P.feed(p, chunk({ choices = { { delta = { tool_calls = {
        { index = 0, id = "call_1", type = "function",
          ["function"] = { name = "bash", arguments = '{"command":' } },
    } } } } }))
    P.feed(p, chunk({ choices = { { delta = { tool_calls = {
        { index = 0, ["function"] = { arguments = '"echo hi"}' } },
    } } } } }))
    P.feed(p, "data: [DONE]\n\n")
    local msg = P.finish(p)
    local p2 = P.new_parser()
    P.feed(p2, chunk({ choices = { { delta = { content = "x" }, finish_reason = "length" } } }))
    check(P.finish(p2).finish == "length", "provider finish_reason carried")
    check(msg.content == "Hello", "provider content")
    check(table.concat(p.reasoning) == "thinking...", "provider reasoning")
    check(msg.tool_calls and #msg.tool_calls == 1, "provider tool calls")
    check(msg.tool_calls[1]["function"].name == "bash", "provider tool name")
    check(msg.tool_calls[1]["function"].arguments == '{"command":"echo hi"}', "provider tool args")
    check(P.retryable("HTTP 429: rate limit"), "provider retry 429")
    check(P.retryable("HTTP 500: boom"), "provider retry 500")
    check(not P.retryable("HTTP 401: auth"), "provider no retry 401")
    check(P.retryable("http error: timeout"), "provider retry network")

    -- usage：DeepSeek 把用量放在流末尾的独立 chunk 里，那条 choices 是空数组。
    -- 旧实现只处理 choices[1]，整条 usage 被丢掉 → 命中率无从观测。
    local pu = P.new_parser()
    local usage_events = 0
    local seen
    for _, c in ipairs({
        chunk({ choices = { { delta = { content = "hi" } } } }),
        chunk({ choices = { { delta = {}, finish_reason = "stop" } } }),
        chunk({ choices = {}, usage = {
            prompt_tokens = 12000, completion_tokens = 30, total_tokens = 12030,
            prompt_cache_hit_tokens = 11000, prompt_cache_miss_tokens = 1000,
        } }),
    }) do
        for _, ev in ipairs(P.feed(pu, c)) do
            if ev.type == "usage" then
                usage_events = usage_events + 1
                seen = ev.usage
            end
        end
    end
    check(usage_events == 1, "provider usage event once")
    check(seen and seen.prompt == 12000, "provider usage prompt")
    check(seen and seen.cache_hit == 11000, "provider usage cache hit")
    check(seen and seen.cache_miss == 1000, "provider usage cache miss")
    check(P.finish(pu).content == "hi", "provider usage chunk does not break content")

    -- OpenAI 风格的 prompt_tokens_details.cached_tokens 也要认
    local pu2 = P.new_parser()
    for _, ev in ipairs(P.feed(pu2, chunk({ choices = {}, usage = {
        prompt_tokens = 5000, completion_tokens = 1,
        prompt_tokens_details = { cached_tokens = 4000 },
    } }))) do
        if ev.type == "usage" then seen = ev.usage end
    end
    check(seen and seen.cache_hit == 4000 and seen.cache_miss == 1000,
        "provider usage openai style")
end

-- token/context helpers
do
    local P = require("core.provider")
    check(P.context_overflow("HTTP 400: context_length_exceeded"), "provider context overflow")
    check(P.context_overflow("HTTP 400: maximum context length exceeded"), "provider max context")
    check(not P.context_overflow("HTTP 401: auth"), "provider normal 400 not overflow")
    local lim = P.output_limit({ context_window = 64000, input_tokens = 16000,
        reserve_tokens = 8192, max_output_tokens = 8192 })
    check(lim == 8192, "provider output limit roomy")
    -- room = 20000-18000-1000 = 1000：如实返回 1000，**不抬回 1024**。
    -- 抬回下限 = 明知塞不下还发请求，回来 finish=length + 空 content，
    -- 既不是 API 错误也触发不了压缩，用户只看到空白。
    local lim2 = P.output_limit({ context_window = 20000, input_tokens = 18000,
        reserve_tokens = 1000, max_output_tokens = 8192 })
    check(lim2 == 1000, "provider output limit honest, not floored")
    local lim3 = P.output_limit({ context_window = 20000, input_tokens = 19000,
        reserve_tokens = 1000, max_output_tokens = 8192 })
    check(lim3 == 0, "provider output limit zero when input eats the window")
    check(P.room_left({ context_window = 20000, input_tokens = 19000,
        reserve_tokens = 1000 }) == 0, "provider room_left arithmetic")
    check(P.room_left({ context_window = 0, input_tokens = 10 }) == nil,
        "provider room_left nil when window unknown")
    check(P.context_overflow("context overflow: estimated input 9000 tokens"), 
        "provider recognizes locally synthesized overflow")
end

-- usage 累积与命中率
do
    local Ctx = require("context")
    local ctx = Ctx.new({ api_key = "x" })
    check(ctx:cache_ratio() == nil, "cache_ratio nil when unused")
    check(type(ctx.settings.on_usage) == "function", "on_usage wired")
    ctx:add_usage({ prompt = 12000, completion = 30, cache_hit = 11000, cache_miss = 1000 })
    ctx:add_usage({ prompt = 8000, completion = 10, cache_hit = 0, cache_miss = 8000 })
    local s = ctx.session.usage
    check(s.requests == 2, "usage requests accumulated")
    check(s.prompt == 20000 and s.completion == 40, "usage tokens accumulated")
    check(s.cache_hit == 11000 and s.cache_miss == 9000, "usage cache accumulated")
    local r = ctx:cache_ratio()
    check(r and math.abs(r - 0.55) < 1e-9, "cache_ratio value")
    -- 缺 cache_miss 字段时按 prompt-hit 推
    ctx:add_usage({ prompt = 1000, cache_hit = 250 })
    check(ctx.session.usage.cache_miss == 9750, "usage miss derived from prompt")

    -- 没有真 usage 的请求（provider 的 estimated 兜底）不该被算成"全 miss"：
    -- 网关不返 usage 的晚上会把命中率凭空压到 0%。只记 requests/prompt/完成量。
    local before_hit, before_miss = ctx.session.usage.cache_hit, ctx.session.usage.cache_miss
    local before_denom = ctx.session.usage.prefix_denom or 0
    ctx:add_usage({ prompt = 5000, completion = 20, estimated = true })
    check(ctx.session.usage.cache_hit == before_hit, "estimated usage adds no cache hit")
    check(ctx.session.usage.cache_miss == before_miss, "estimated usage adds no cache miss")
    check((ctx.session.usage.prefix_denom or 0) == before_denom,
        "estimated usage adds no prefix denom")
    check(ctx.session.usage.requests == 4, "estimated usage still counts a request")
    check(ctx.session.usage.usage_unknown == 1, "estimated usage is counted as unknown")
    check(ctx.session.usage.last.cache_unknown == true, "estimated last marks cache_unknown")

    -- reset 分账：fold / hard_window / window 各记各的，命中率抖动才能归因。
    ctx:note_cache_reset("fold", { dropped = 3, chars = 900 })
    ctx:note_cache_reset("hard_window", { dropped = 7 })
    ctx:note_cache_reset("window", { dropped = 2 })
    check(ctx.session.usage.reset_fold == 1 and ctx.session.usage.reset_hard == 1
        and ctx.session.usage.reset_window == 1, "cache resets are counted per cause")
    check(ctx.session.usage.last_reset.kind == "window"
        and ctx.session.usage.last_reset.dropped == 2, "last cache reset is recorded")

    -- 位移账：官方缓存规则下 trim 的代价≈位移量，不是整窗作废。所以只在真丢了
    -- 消息（dropped>0）时才累计 chars/次数；零位移的 reset（如 400 重试）不能摊薄均值。
    local u0 = ctx.session.usage
    local trim0, chars0 = u0.trim_events, u0.dropped_chars
    ctx:note_cache_reset("other", { dropped = 0, chars = 0, retry = true })
    check(u0.trim_events == trim0 and u0.dropped_chars == chars0,
        "zero-displacement reset does not enter the trim ledger")
    ctx:note_cache_reset("hard_window", { dropped = 4, chars = 9000 })
    check(u0.trim_events == trim0 + 1 and u0.dropped_chars == chars0 + 9000,
        "trim ledger accumulates displacement")
    local rs = ctx:reset_stats()
    check(rs and rs.trim_events == u0.trim_events and rs.dropped_chars == u0.dropped_chars,
        "reset_stats exposes the trim ledger")
    check(rs.trim_chars_avg and math.abs(rs.trim_chars_avg
        - rs.dropped_chars / rs.trim_events) < 1e-6,
        "reset_stats averages displacement per trim")
    -- miss_ring 条目要自带位移量：last_reset 是快照会被后来的 reset 覆盖，
    -- 复盘「这次 trim 贵在哪」只能靠随条目落盘的 dc/dm。
    ctx:add_usage({ prompt = 30000, completion = 10, cache_hit = 20000, cache_miss = 10000 })
    local tail = ctx.session.usage.miss_ring[#ctx.session.usage.miss_ring]
    check(tail and tail.r == "hard_window" and tail.dc == 9000 and tail.dm == 4,
        "miss_ring entry carries the displacement that caused it")

    -- 落盘再恢复：分账计数要跨进程活下来。
    local Mem = require("core.memory")
    local mdir = os.tmpname()
    os.remove(mdir)
    os.execute("mkdir -p " .. shq(mdir))
    local mem = assert(Mem.new({ dir = mdir }))
    ctx.session.usage.reset_fold = 4
    ctx.session.usage.reset_hard = 2
    local saved_kind = ctx.session.usage.last_reset.kind
    check(mem:save_usage(ctx.session.id, ctx.session.usage), "usage saved")
    local loaded = mem:load_usage(ctx.session.id)
    check(loaded and loaded.reset_fold == 4 and loaded.reset_hard == 2,
        "cache reset counters persist")
    -- 断言「落盘什么就恢复什么」，别写死种类：上面的位移账用例会改动 last_reset，
    -- 写死 kind 等于测测试自己的副作用，不是测序列化。
    check(loaded and type(loaded.last_reset) == "table"
        and loaded.last_reset.kind == saved_kind, "last cache reset persists")
    local back = Ctx.new({ api_key = "x" })
    check(back:restore_usage(loaded), "usage restored")
    check(back.session.usage.reset_fold == 4 and back.session.usage.reset_window == 1,
        "cache reset counters restored")
    check(back.session.usage.last_reset and back.session.usage.last_reset.kind == saved_kind,
        "last cache reset restored")
    check(back.session.usage.trim_events == u0.trim_events
        and back.session.usage.dropped_chars == u0.dropped_chars,
        "trim ledger persists across processes")
    mem:close()
    os.execute("rm -rf " .. shq(mdir))
end

-- 可复用前缀命中率：hit / min(上一轮 prompt, 本轮 prompt)
-- 这是"前缀有没有位移"的口径；cache_ratio 会被新增的工具输出稀释。
do
    local Ctx = require("context")

    local function fresh()
        local seen = {}
        local ctx = Ctx.new({ api_key = "x" })
        ctx:on("prefix_drop", function(d) seen[#seen + 1] = d end)
        return ctx, seen
    end

    local ctx, drops = fresh()
    -- 首轮没有"上一轮"，无法判断可复用前缀
    ctx:add_usage({ prompt = 10000, cache_hit = 0, cache_miss = 10000 })
    check(ctx.session.usage.prefix_denom == 0, "prefix denom 0 on first request")
    check(ctx:prefix_ratio() == nil, "prefix_ratio nil on single request")
    check(#drops == 0, "no prefix warning on first request")

    -- 第二轮：前缀 10000 全命中，新增 3000 按 miss 计价。
    -- cache_ratio 只有 71%，但前缀其实完全复用。
    ctx:add_usage({ prompt = 13000, cache_hit = 10000, cache_miss = 3000 })
    local one = ctx.session.usage.prefix_denom
    check(one == 10000, "prefix denom = min(prev, now)")
    check(ctx.session.usage.prefix_hit == 10000, "prefix hit capped by denom")
    check(ctx:prefix_ratio() == 1, "prefix_ratio perfect reuse")
    local cr = ctx:cache_ratio()
    check(cr and math.abs(cr - (10000 / 23000)) < 1e-9, "cache_ratio diluted by new tokens")
    check(#drops == 0, "no prefix warning when prefix reused")

    -- 上一轮比本轮长（压缩/裁剪）：分母取本轮
    local ctx2 = fresh()
    ctx2:add_usage({ prompt = 40000, cache_hit = 0, cache_miss = 40000 })
    ctx2:add_usage({ prompt = 8000, cache_hit = 7900, cache_miss = 100 })
    check(ctx2.session.usage.prefix_denom == 8000, "prefix denom = now when now smaller")
    check(ctx2:prefix_ratio() == 7900 / 8000, "prefix_ratio uses now as denom")

    -- 前缀真坏了：只有 20% 命中，且超过告警门槛 → 每个 turn 只报一次
    local ctx3, drops = fresh()
    ctx3.session.turn = 5
    ctx3:add_usage({ prompt = 20000, cache_hit = 0, cache_miss = 20000 })
    ctx3:add_usage({ prompt = 20000, cache_hit = 4000, cache_miss = 16000 })
    check(#drops == 1, "prefix drop warned once")
    local d = drops[1]
    check(d and math.abs(d.ratio - 0.2) < 1e-9, "prefix drop ratio")
    check(d and d.prev_prompt == 20000 and d.prompt == 20000, "prefix drop prompts recorded")
    ctx3:add_usage({ prompt = 20000, cache_hit = 4000, cache_miss = 16000 })
    check(#drops == 1, "prefix drop warned at most once per turn")
    ctx3.session.turn = 6
    ctx3:add_usage({ prompt = 20000, cache_hit = 4000, cache_miss = 16000 })
    check(#drops == 2, "prefix drop warns again on the next turn")

    -- 短会话（低于 PREFIX_WARN_MIN_PROMPT）不告警，避免启动时噪音
    local ctx4, drops = fresh()
    ctx4:add_usage({ prompt = 500, cache_hit = 0, cache_miss = 500 })
    ctx4:add_usage({ prompt = 500, cache_hit = 0, cache_miss = 500 })
    check(ctx4:prefix_ratio() == 0, "prefix_ratio 0 when nothing reused")
    check(#drops == 0, "no prefix warning for short prompts")
end

-- utf8 sanitize / debug log
do
    local T = require("core.text")
    local s, n = T.sanitize("hello \255 world")
    check(n == 1 and s:find("hello", 1, true) ~= nil, "text invalid byte")
    local ok, n2 = T.sanitize("ok ✓")
    check(n2 == 0 and ok == "ok ✓", "text valid utf8")
    local _, n3 = T.sanitize("\237\160\128")
    check(n3 > 0, "text surrogate")
    check(T.base64("abc") == "YWJj", "text base64")

    local Debug = require("core.debug")
    local path = os.tmpname()
    local d = assert(Debug.new(path))
    -- 契约：文件名插 pid（多实例不抢写同一文件），所以真实路径 ≠ 传入路径。
    check(d.path ~= path and d.path:find("-", 1, true) ~= nil, "debug log pid 后缀")
    d:log("test", { a = 1, big = string.rep("x", 20000) })
    d:close()
    local f = assert(io.open(d.path))
    local line = f:read("*l")
    f:close()
    os.remove(d.path)
    check(line and line:find('"event":"test"', 1, true) ~= nil, "debug log")
    -- 契约：超长字段截断并留原长标记，日志不会被单个大字段撑爆。
    check(#line < 9000 and line:find("big_truncated", 1, true) ~= nil, "debug log 截断")
    check(line:find('"big_bytes":20000', 1, true) ~= nil, "debug log 原长")
    -- 契约：指纹稳定且区分内容（长且重复的字段靠它比对，不再整段落盘）。
    check(Debug.hash("abc") == Debug.hash("abc") and Debug.hash("abc") ~= Debug.hash("abd"),
        "debug hash")
end

-- agent loop（mock provider/tools/session）
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 4 })
    local calls = 0
    local provider = {
        stream = function(_, _, _, _)
            calls = calls + 1
            if calls == 1 then
                return {
                    role = "assistant", content = "",
                    tool_calls = { {
                        id = "call_1", type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"echo hi"}' },
                    } },
                }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local tools = {
        schemas = function() return {} end,
        execute = function(_, name, args) return "tool-ok:" .. tostring(args.command) end,
    }
    local session = { append = function() end, save = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local text, err = agent:run("hi")
    check(err == nil and text == "done", "agent final")
    check(ctx.session.messages[1].role == "system", "agent system")
    check(ctx.session.messages[2].role == "user", "agent user")
    check(ctx.session.messages[3].role == "assistant", "agent assistant tool call")
    check(ctx.session.messages[4].role == "tool", "agent tool result")
    check(ctx.session.messages[4].content == "tool-ok:echo hi", "agent tool content")
    check(calls == 2, "agent loop count")
end

-- 卡住检测的两种误判（都实际踩过）：
--   1) 「同一结果重复」曾按整轮累计计数，中间夹着别的进展也会熔断；
--   2) 「被 hook/策略拦住」被当成「没进展」，收尾时逼模型对着原问题硬答。
do
    local Context = require("context")
    local Agent = require("core.agent")

    local function agent_for(steps, tools, opts)
        local ctx = Context.new({ cwd = "/tmp", max_turns = (opts and opts.max_turns) or 10 })
        local i, finalized, finalized_n = 0, nil, -1
        local provider = {
            -- ts == nil 才是收尾请求（_finalize 不带 tools），别用轮数判断：
            -- 熔断后仍然会调一次 stream，按轮数走会又发一条 tool_call。
            stream = function(msgs, ts)
                if ts == nil then
                    finalized = msgs[#msgs] and msgs[#msgs].content or ""
                    finalized_n = 0
                    return { role = "assistant", content = "wrap" }
                end
                i = i + 1
                if i <= #steps then
                    return { role = "assistant", content = "",
                        tool_calls = { { id = "c" .. i, type = "function",
                            ["function"] = { name = steps[i].name,
                                arguments = steps[i].args } } } }
                end
                return { role = "assistant", content = "done" }
            end,
        }
        local base = {
            schemas = function() return {} end,
            execute = function(_, name, args) return tostring(steps[(args and args.i) or 0]) end,
        }
        for k, v in pairs(tools or {}) do base[k] = v end
        local agent = Agent.new(ctx, provider, base,
            { append = function() end, save = function() end })
        local kinds = {}
        ctx:on("turn_limit", function(info) kinds[#kinds + 1] = info.kind or "?" end)
        return agent, function() return finalized, finalized_n, kinds end
    end

    -- 1) 同一结果第 3 次出现，但中间有别的进展 → 不许熔断
    do
        local steps = {
            { name = "bash", args = '{"i":1}' },
            { name = "bash", args = '{"i":2}' },
            { name = "bash", args = '{"i":1}' },
            { name = "bash", args = '{"i":2}' },
            { name = "bash", args = '{"i":1}' },
        }
        local executed = 0
        local agent, state = agent_for(steps, {
            execute = function(_, name, args)
                executed = executed + 1
                return (args.i == 1) and "clean-tree" or "other-noise"
            end,
        })
        local text, err = agent:run("hi")
        local _, _, kinds = state()
        -- 跑完 5 步后模型自己收尾（"done"），不是熔断后的 "wrap"
        check(err == nil and text == "done", "non-consecutive repeats keep running")
        check(executed == 5, "non-consecutive repeats executed all calls (" .. executed .. ")")
        check(#kinds == 0, "non-consecutive repeats never trip the breaker")
    end

    -- 2) 真·连续同一结果 → 仍然熔断（旧行为不能丢）
    do
        local steps = {}
        for i = 1, 5 do
            steps[i] = { name = "bash", args = '{"i":' .. i .. '}' }
        end
        local agent, state = agent_for(steps, {
            execute = function() return "clean-tree" end,
        })
        local text = agent:run("hi")
        local _, _, kinds = state()
        check(text == "wrap", "consecutive identical results still end the loop")
        check(kinds[1] == "repeat", "consecutive identical results report reason=repeat")
    end

    -- 3) 被 hook 拦住：连续 2 次就转人工，收尾文案不能是「用已有结果回答原问题」
    do
        local steps = {}
        for i = 1, 6 do
            steps[i] = { name = "write", args = '{"i":' .. i .. '}' }
        end
        local executed = 0
        local agent, state = agent_for(steps, {
            has_hooks = function(_, kind) return kind == "before_tool" end,
            before_tool = function()
                return "blocked by hook plan: plan 模式只读，需要用户 rm .plan 退出"
            end,
            execute = function() executed = executed + 1; return "ok" end,
        })
        local text = agent:run("hi")
        local finalized, finalized_n, kinds = state()
        check(text == "wrap", "blocked calls hand control back to the user")
        check(executed == 0, "blocked calls never reach execute")
        check(kinds[1] == "blocked", "blocked calls report reason=blocked (" .. tostring(kinds[1]) .. ")")
        check(finalized_n == 0, "blocked wrap-up request carries no tools")
        check(finalized:find("这件事现在做不了", 1, true) ~= nil,
            "blocked wrap-up asks for the human action, not the original answer")
        check(finalized:find("用户原问题", 1, true) == nil,
            "blocked wrap-up drops the answer-the-original-question template")
    end
end

-- 旧会话 system prompt 必须刷新；统一 loop 不按问题文本切工具
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 10 })
    ctx.session.messages = {
        { role = "system", content = "OLD SYSTEM" },
        { role = "user", content = "hi" },
    }
    local tools = { schemas = function() return {} end, execute = function() end }
    local appends = 0
    local agent = Agent.new(ctx, {}, tools, { append = function() appends = appends + 1 end })
    agent:ensure_system()
    check(ctx.session.messages[1].content ~= "OLD SYSTEM", "system prompt refresh")
    check(ctx.session.messages[1].content:find("simple yes/no/status/version", 1, true) ~= nil,
        "system prompt refresh content")
    check(appends == 0, "system prompt refresh does not duplicate")

    local ctx3 = Context.new({ cwd = "/tmp", max_turns = 10 })
    ctx3.session.todos = {
        { content = "STALE-DOC-TASK", status = "in_progress" },
    }
    local n3, final3 = 0, nil
    local captured3
    local provider3 = {
        stream = function(msgs, ts)
            captured3 = msgs
            n3 = n3 + 1
            if n3 <= 2 then
                check(ts and #ts == 1 and ts[1]["function"].name == "web", "weather web tool exposed")
                return {
                    role = "assistant", content = "",
                    tool_calls = { { id = "w" .. n3, type = "function",
                        ["function"] = { name = "web", arguments = '{"url":"https://wttr.in/Hangzhou?format=j1","max_chars":' .. tostring(n3 * 10000) .. '}' } } },
                }
            end
            final3 = "杭州明天有雨"
            return { role = "assistant", content = final3 }
        end,
    }
    local web_tools = {
        schemas = function()
            return { { type = "function", ["function"] = { name = "web", description = "fetch" } } }
        end,
        execute = function(_, name, args) return "weather-data:" .. tostring(args.url) end,
    }
    local a3 = Agent.new(ctx3, provider3, web_tools, { append = function() end, save = function() end })
    local ans3, err3 = a3:run("明天杭州天气如何")
    check(err3 == nil and ans3 == final3, "weather question answer")
    check(n3 == 3, "weather question can retry web then answer")
    local saw_tool, saw_stale_todo = false, false
    for _, m in ipairs(captured3 or {}) do
        if m.role == "tool" then saw_tool = true end
        if type(m.content) == "string" and m.content:find("STALE-DOC-TASK", 1, true) then
            saw_stale_todo = true
        end
    end
    check(saw_tool, "weather tool result returned to model")
    check(not saw_stale_todo, "stale todo is not injected into the prompt")
end

-- 循环被迫结束：收尾请求（不带 tools）+ 重复调用熔断
do
    local Context = require("context")
    local Agent = require("core.agent")

    -- 1) max_turns 用尽：最后一次请求不要 tools，且结论落地
    local ctx = Context.new({ cwd = "/tmp", max_turns = 3 })
    local reqs, events, results = {}, {}, {}
    local provider = {
        stream = function(msgs, tools)
            reqs[#reqs + 1] = { tools = tools, n = #msgs, last = msgs[#msgs] }
            if tools then
                return {
                    role = "assistant", content = "",
                    tool_calls = { {
                        id = "c" .. #reqs, type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"ls"}' },
                    } },
                }
            end
            return { role = "assistant", content = "总结：已看目录，下一步装依赖。" }
        end,
    }
    local tool_seq = 0
    local tools = {
        schemas = function() return { { type = "function" } } end,
        execute = function(_, name, args)
            tool_seq = tool_seq + 1
            return "ok:" .. tostring(args.command) .. ":" .. tool_seq
        end,
    }
    local session = { append = function(_, m) results[#results + 1] = m end, save = function() end }
    ctx:on("turn_limit", function(info) events[#events + 1] = info end)
    local agent = Agent.new(ctx, provider, tools, session)
    local text, err = agent:run("hi")

    check(err == nil, "turn limit no error")
    check(text == "总结：已看目录，下一步装依赖。", "turn limit keeps conclusions")
    check(#reqs == 4, "turn limit one extra request")
    check(reqs[1].tools ~= nil and reqs[3].tools ~= nil, "turn limit tool requests have tools")
    check(reqs[4].tools == nil, "turn limit finalize without tools")
    check(reqs[4].last.role == "user" or reqs[4].last.role == "system", "turn limit finalize appends note")
    check(type(reqs[4].last.content) == "string"
        and reqs[4].last.content:find("used all 3 tool-loop turns", 1, true) ~= nil,
        "turn limit note explains why")
    check(reqs[4].last.content:find("用户原问题：hi", 1, true) ~= nil,
        "turn limit note includes original question")
    check(#events == 1 and events[1].turns == 3, "turn limit event")
    check(events[1] and events[1].reason:find("used all 3", 1, true) ~= nil, "turn limit reason")
    local last = ctx.session.messages[#ctx.session.messages]
    check(last.role == "assistant" and last.content == text, "turn limit answer is a session message")

    -- 2) 同一批工具调用连续重复 → 熔断，不等 max_turns
    local ctx2 = Context.new({ cwd = "/tmp", max_turns = 128 })
    local n2, ev2, final2 = 0, {}, nil
    local provider2 = {
        stream = function(msgs, tools)
            n2 = n2 + 1
            if tools then
                return {
                    role = "assistant", content = "",
                    tool_calls = { {
                        id = "x" .. n2, type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"sleep 1"}' },
                    } },
                }
            end
            final2 = "卡住了，我停下来汇报。"
            return { role = "assistant", content = final2 }
        end,
    }
    ctx2:on("turn_limit", function(info) ev2[#ev2 + 1] = info end)
    local agent2 = Agent.new(ctx2, provider2, tools, { append = function() end, save = function() end })
    local t2, e2 = agent2:run("go")
    check(e2 == nil and t2 == final2, "repeat breaker keeps conclusions")
    check(Agent.REPEAT_LIMIT == 4 and n2 == 5, "repeat breaker stops early")
    check(#ev2 == 1 and ev2[1].reason:find("repeated", 1, true) ~= nil, "repeat breaker reason")

    -- 3) 命令不同但结果相同 → 无进展熔断
    local ctx4 = Context.new({ cwd = "/tmp", max_turns = 64 })
    local n4, ev4, final4 = 0, {}, nil
    local provider4 = {
        stream = function(msgs, tools)
            n4 = n4 + 1
            if tools then
                return {
                    role = "assistant", content = "",
                    tool_calls = { {
                        id = "z" .. n4, type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"echo ' .. n4 .. '"}' },
                    } },
                }
            end
            final4 = "结果没有变化，停了。"
            return { role = "assistant", content = final4 }
        end,
    }
    local flat_tools = {
        schemas = function() return { { type = "function" } } end,
        execute = function() return "same output" end,
    }
    ctx4:on("turn_limit", function(info) ev4[#ev4 + 1] = info end)
    local agent4 = Agent.new(ctx4, provider4, flat_tools, { append = function() end, save = function() end })
    local t4, e4 = agent4:run("go")
    check(e4 == nil and t4 == final4, "result repeat breaker keeps conclusions")
    check(Agent.RESULT_REPEAT_LIMIT == 3 and n4 == 4, "result repeat breaker stops early")
    check(#ev4 == 1 and ev4[1].reason:find("result repeated", 1, true) ~= nil,
        "result repeat breaker reason")

    -- 4) 不同的工具调用不算卡住
    local ctx3 = Context.new({ cwd = "/tmp", max_turns = 6 })
    local n3, ev3 = 0, 0
    local provider3 = {
        stream = function(msgs, tools)
            n3 = n3 + 1
            if tools then
                return {
                    role = "assistant", content = "",
                    tool_calls = { {
                        id = "y" .. n3, type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"echo ' .. n3 .. '"}' },
                    } },
                }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    ctx3:on("turn_limit", function(info)
        ev3 = ev3 + 1
        if info.reason:find("repeated", 1, true) then check(false, "distinct calls must not trip breaker") end
    end)
    local agent3 = Agent.new(ctx3, provider3, tools, { append = function() end, save = function() end })
    agent3:run("修改 lua/core/agent.lua 的代码")
    check(n3 == 7 and ev3 == 1, "distinct calls run to turn limit")
end

-- context_turns：作为近期尾巴的 user 轮数上限
do
    local Context = require("context")
    local Agent = require("core.agent")
    local Compact = require("core.compact")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 20000, context_turns = 4 })
    ctx.session.messages = { { role = "system", content = "sys" } }
    for i = 1, 12 do
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "user", content = "question " .. i .. " " .. string.rep("x", 400),
        }
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "assistant", content = "answer " .. i .. " " .. string.rep("y", 400),
        }
    end
    local agent = Agent.new(ctx, {}, {}, {})
    local c = agent:compactor()
    check(c.tail_turn_cap == 4, "context_turns wired into tail turn cap")

    local p = c:plan(ctx.session.messages)
    local users = 0
    for i = p.start, #ctx.session.messages do
        if ctx.session.messages[i].role == "user" then users = users + 1 end
    end
    check(users <= 4, "tail respects context_turns turn cap")
    check(users >= 1, "tail keeps at least one turn")

    -- 尾巴受字符预算约束
    check(p.tail_chars <= c:tail_budget(p.avail) + 200, "tail respects char budget")

    -- 尾巴绝不以孤立的 tool 结果开头
    check(ctx.session.messages[p.start].role ~= "tool", "tail not orphan tool")
end

-- compact.lua 纯逻辑：尾巴对齐 / 用户原话预算 / 摘要输入裁剪
do
    local C = require("core.compact")
    local function mk(n)
        local m = { { role = "system", content = string.rep("s", 1500) }, { role = "user", content = "TASK" } }
        for i = 1, n do
            m[#m + 1] = { role = "user", content = "q" .. i .. " " .. string.rep("q", 200) }
            m[#m + 1] = { role = "assistant", content = "", tool_calls = { { id = "c" .. i,
                type = "function", ["function"] = { name = "bash", arguments = '{"command":"ls"}' } } } }
            m[#m + 1] = { role = "tool", tool_call_id = "c" .. i, content = string.rep("x", 1200) }
            m[#m + 1] = { role = "tool", tool_call_id = "c" .. i, content = string.rep("y", 1200) }
        end
        return m
    end
    local msgs = mk(30)

    -- 扫预算：尾巴永远不以 tool 开头
    local bad = 0
    for budget = 8000, 200000, 997 do
        local c = C.new({ budget_chars = budget })
        local p = c:plan(msgs)
        if p.ok and msgs[p.start].role == "tool" then bad = bad + 1 end
    end
    check(bad == 0, "compact tail never starts with tool result")

    local c = C.new({ budget_chars = 40000 })
    local p = c:plan(msgs)
    check(#p.kept_user > 0, "compact hoists user turns")
    local kept_chars = 0
    for _, m in ipairs(p.kept_user) do kept_chars = kept_chars + C.msg_chars(m) end
    check(kept_chars <= c:keep_user_budget(p.avail), "compact user turns within budget")

    -- 逐字保留的用户消息不能重复进摘要输入
    local text = c:serialize(p.region, p.keep)
    local dup = false
    for _, m in ipairs(p.kept_user) do
        if text:find(m.content, 1, true) then dup = true end
    end
    check(not dup, "compact does not duplicate hoisted user turns")

    -- 送摘要的 tool 结果要截断
    local longest = 0
    for line in text:gmatch("[^\n]+") do
        if line:find("^%[Tool result%]") then longest = math.max(longest, #line) end
    end
    check(longest <= c.summarize_tool_chars + 200, "compact clips tool results for summary")

    -- 地板值必须按预算夹住（小预算不能被绝对地板吃光）
    local tiny = C.new({ budget_chars = 2000 })
    check(tiny:keep_user_budget() <= 500, "keep_user budget clamped by window")
    check(tiny:tail_budget() <= math.floor(2000 / 2), "tail budget clamped by window")
    check(tiny:pin_cap() <= math.floor(2000 / 8), "pin cap clamped by window")

    -- 压缩后规模必须把**固定前缀**算进去，否则迟滞线低于实际大小，
    -- 下一条消息就再次触发压缩（每轮压一次，缓存全毁）。
    local seen_prompt
    local ok_fold = c:fold(msgs, function(_, prompt)
        seen_prompt = prompt
        return "## Goal\nx"
    end)
    check(ok_fold.ok, "compact fold ok")
    -- fold 必须真的把长度约束传下去，而不是只在 digest_prompt() 里存在
    check(seen_prompt and seen_prompt:find("Hard limit", 1, true) ~= nil,
        "compact fold passes length-constrained prompt")
    check(seen_prompt and seen_prompt:find(tostring(c:digest_max_chars()), 1, true) ~= nil,
        "compact fold prompt carries digest cap number")
    local pinned_chars = 0
    for i = 1, ok_fold.plan.head do pinned_chars = pinned_chars + C.msg_chars(msgs[i]) end
    check(pinned_chars > 0, "compact plan has pinned prefix")
    check(ok_fold.stats.after_chars >= pinned_chars,
        "compact after_chars includes pinned prefix")
    check(ok_fold.rearm_chars > ok_fold.stats.after_chars,
        "compact rearm is above post-fold size")

    -- 摘要失败要优雅降级，不能抛错
    local r = c:fold(msgs, function() return nil, "boom" end)
    check(not r.ok and tostring(r.reason):find("summarize failed", 1, true) ~= nil,
        "compact degrades on summarize failure")

    -- 摘要长度约束写进提示词（模型对具体数字敏感，对 "terse" 不敏感）
    check(c:digest_max_chars() >= 800, "compact digest cap floor")
    check(c:digest_prompt():find("Hard limit", 1, true) ~= nil,
        "compact digest prompt has hard limit")

    -- 摘要比折叠区小不了多少 => 拒绝检查点（净亏损，还多花一次调用）
    local huge_digest = string.rep("z", c:digest_max_chars() * 3)
    local rj = c:fold(msgs, function() return huge_digest end)
    check(not rj.ok and rj.rejected == true, "compact rejects oversized digest")

    -- 最新一条消息超大时，尾巴绝不能变成空的：丢掉它等于丢掉"刚才发生了什么"
    local big = { { role = "system", content = "sys" }, { role = "user", content = "TASK" } }
    for i = 1, 6 do
        big[#big + 1] = { role = "user", content = "u" .. i }
        big[#big + 1] = { role = "assistant", content = string.rep("A", 5000) }
        big[#big + 1] = { role = "tool", tool_call_id = "c" .. i, content = string.rep("T", 5000) }
    end
    local pc = C.new({ budget_chars = 12000 })
    local pb = pc:plan(big, { tail_scale = 1 })
    check(pb.ok, "compact plans with oversized tail messages")
    check(pb.start <= #big, "compact keeps the newest message in the tail")
    check(pb.tail_chars > 0, "compact tail is never empty")

    -- 单条 tool 结果本身就超预算：按 msg_cap 截一刀，且发出去的视图里
    -- 那条消息确实短了，原文不动
    local giant = string.rep("G", 18000)
    local gm = { { role = "system", content = "sys" }, { role = "user", content = "TASK" },
                 { role = "tool", tool_call_id = "g1", content = giant } }
    local gc = C.new({ budget_chars = 64000 })
    local gcap = gc:msg_cap()
    check(gcap > 0 and gcap < #giant, "compact msg_cap is below a huge tool result")
    local gp = gc:plan(gm, { tail_scale = 1 })
    check(gp.clip and gp.clip[3] == gcap, "compact plan clips a huge tool result")
    check(gp.clip_n == 1 and gp.clipped_chars == C.msg_chars(gm[3]) - gcap,
        "compact plan reports clipped chars")
    local gclips = gc:clips(gm)
    check(gclips and gclips[3] == gcap, "compact clips() maps absolute index")
    local gv = C.clip_message(gm[3], gclips[3])
    check(#gv.content <= gcap, "compact clip_message shrinks the tool result")
    check(gv.content:sub(1, 4) == "GGGG", "compact clip keeps the head")
    check(#gm[3].content == #giant, "compact clip leaves the original intact")
    check(gv.tool_call_id == "g1", "compact clip keeps tool_call_id")
    -- 非 tool 消息永不被截：assistant 的 tool_calls 是配对的，user 原话是约束
    local am = { { role = "system", content = "s" }, { role = "user", content = "TASK" },
                 { role = "assistant", content = giant },
                 { role = "user", content = giant } }
    check(gc:clips(am) == nil, "compact never clips assistant/user messages")
    -- 钉住的前缀不动
    local pm = { { role = "system", content = "s" }, { role = "user", content = "TASK" },
                 { role = "tool", tool_call_id = "p", content = giant } }
    check(gc:clips(pm)[3] == gcap, "compact clips tool messages after the pinned head")
    -- 截断标记要能指路（告诉模型重跑窄一点的命令）
    local clipped = C._clip_mid(giant, gcap)
    check(clipped:find("re-run the command narrower", 1, true) ~= nil,
        "compact clip marker tells the model what to do")

    -- 尾巴"没东西可折"时逐级缩小尾巴重试，并把试过的倍数报出来
    local short = { { role = "system", content = "s" }, { role = "user", content = "TASK" },
                    { role = "assistant", content = string.rep("A", 300) },
                    { role = "tool", tool_call_id = "c", content = string.rep("T", 300) } }
    local rs = pc:fold(short, function() return "## Goal\nx" end)
    check(not rs.ok, "compact refuses to fold a short session")
    check(tostring(rs.reason):find("tail scales tried", 1, true) ~= nil,
        "compact reports tail scales tried")
end

-- memory
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Memory = require("core.memory")
    local mem, merr = Memory.new({ dir = dir, max_mb = 32 })
    check(mem ~= nil, "memory open: " .. tostring(merr))
    if mem then
        local locked, lerr = Memory.new({ dir = dir, max_mb = 32 })
        check(locked ~= nil and locked.lock_busy == true and locked.readonly == true,
            "memory lock degrade readonly: " .. tostring(lerr))
        if locked then
            check(locked:put("/agent/knowledge", "x", { c = 1 }) == false, "memory readonly no write")
            locked:close()
        end
        local reader = Memory.new({ dir = dir, max_mb = 32, readonly = true })
        check(reader ~= nil, "memory readonly lock")
        if reader then reader:close() end
        check(mem:remember_fact("cpp", "move semantics", { "cpp" }) == true, "memory fact")
        local v = mem:get("/agent/knowledge", "cpp")
        check(v ~= nil and v.c == "move semantics", "memory get")
        check(#mem:recall("move", 5) >= 1, "memory recall")
        local block, items = mem:context("move semantics", { limit = 5 })
        check(type(block) == "string" and #items >= 1, "memory context items")
        check(mem:remember_fact("project", "项目代号是 LITE-42", { "项目" }) == true,
            "memory fact cjk")
        check(#mem:recall("项目代号", 5) >= 1, "memory recall cjk")
        mem:ensure_session("s1", "/proj", "m")
        mem:ensure_session("s2", "/proj", "m")
        mem:remember_turn("s1", 1, "hello", "world")
        check(#mem:recall("hello", 5) >= 1, "memory turn")
        mem:remember_turn("s2", 1, "alpha two", "answer two")
        local s1items = mem:recall("alpha", 10, { session_id = "s1" })
        local leaked = false
        for _, it in ipairs(s1items) do
            if it.key:find("/agent/session/s2/", 1, true) then leaked = true end
        end
        check(not leaked, "memory session scope")

        -- turn 落盘是头尾拼接而非纯头部截断：结论/代码块几乎总在尾部，
        -- 从头砍会把最有用的部分丢掉（旧行为实测：1536 字节内看不到结论）。
        local long_head = "开头背景。" .. string.rep("无关前言，", 300)
        local long_tail = "**结论：保留这一句。**"
        mem:remember_turn("s1", 9, "长回答问题", long_head .. long_tail)
        local tv = mem:get("/agent/session", "s1/turn/9")
        check(tv.a:find("结论：保留这一句", 1, true) ~= nil, "memory turn keeps tail")
        check(tv.a:sub(1, #"开头背景。") == "开头背景。", "memory turn keeps head")
        check(tv.a:find("中间略", 1, true) ~= nil, "memory turn marks elision")
        check(#tv.a <= 1536, "memory turn stays within budget")
        -- 短内容不该被标记污染
        mem:remember_turn("s1", 10, "短问", "短答")
        local sv = mem:get("/agent/session", "s1/turn/10")
        check(sv.a == "短答" and sv.u == "短问", "memory turn short untouched")
        -- turn 是提炼层，必须 permanent(0)：跟着 msg/ 原文用 24h 会让会话
        -- 隔天变成「meta 还在、摘要在 0 条」的空壳。
        local cap_ttl
        local orig_put = mem.put
        mem.put = function(self2, ns, key, value, ttl)
            if key:match("/turn/%d+$") then cap_ttl = ttl end
            return orig_put(self2, ns, key, value, ttl)
        end
        mem:remember_turn("s1", 11, "问", "答")
        mem.put = orig_put
        check(cap_ttl == 0, "memory turn stored permanent")
        -- 原文仍是热区：msg/ 该继续用 short TTL，别一起被改成永久
        check(mem.TTL.long > 0 and mem.TTL.long <= 24 * 3600 * 1000,
              "memory raw transcript stays short-lived")

        -- 工具轮落盘摘要：只留「抓手」字段（命令/路径/查询词），截断到 40 字节。
        -- 工具名单独一条（"bash"）等于没说，完整参数又是最大噪音源。
        mem:remember_turn("s1", 12, "跑个压测", "峰值 12000 QPS。", {
            { name = "bash", args = '{"command":"wrk -t8 -c400 -d30s http://x"}' },
            { name = "read", args = '{"path":"lua/core/memory.lua"}' },
            { name = "third", args = '{"path":"should-be-dropped"}' },
        })
        local dv = mem:get("/agent/session", "s1/turn/12")
        check(type(dv.ta) == "table" and #dv.ta == 2, "memory turn keeps 2 tool digests")
        check(dv.ta[1]:find("bash: wrk", 1, true) == 1, "memory tool digest keeps command")
        check(dv.ta[2]:find("read: lua/core/memory.lua", 1, true) == 1, "memory tool digest keeps path")
        check(#dv.ta[1] <= 60, "memory tool digest stays short")
        check(#dv.tools == 3, "memory tool names still complete")

        -- epoch 折叠：工具轮用「摘要 + 末句」，普通轮用首句；噪声轮不进。
        mem:remember_turn("ep", 1, "压测结果", "好的，我先跑一下。\n峰值 12000 QPS，WAL 确认采用。",
            { { name = "bash", args = '{"command":"wrk -t8 -c400"}' } })
        mem:remember_turn("ep", 2, "架构定了吗", "定了：用 WAL，QPS 提升 4 倍。")
        mem:remember_turn("ep", 3, "好的", "收到。")
        for i = 4, 8 do mem:remember_turn("ep", i, "第" .. i .. "轮推进", "已推进。") end
        local ev = mem:get("/agent/session", "ep/epoch/1-8")
        check(type(ev) == "table", "memory epoch folded at boundary")
        local c = ev and ev.c or ""
        check(c:find("7/8 轮有信息", 1, true) ~= nil, "memory epoch counts noise turns")
        check(c:find("（bash: wrk -t8 -c400）", 1, true) ~= nil, "memory epoch tool digest")
        -- 工具轮取末句而不是"好的，我先跑一下"
        check(c:find("WAL 确认采用", 1, true) ~= nil, "memory epoch tool turn keeps tail")
        -- 普通轮仍走首句
        check(c:find("定了：用 WAL", 1, true) ~= nil, "memory epoch plain turn keeps head")
        check(c:find("收到。", 1, true) == nil, "memory epoch drops noise turn")
        -- 幂等：重复折叠不重写
        local again = mem:fold_epoch("ep", 1, 8)
        check(again == false, "memory epoch fold idempotent")
        -- kind 白名单：epoch 层不混入 turn
        local ep_only = mem:recall("WAL 压测", 10, { session_id = "ep", kind = "epoch" })
        local ok_kind = #ep_only > 0
        for _, it in ipairs(ep_only) do
            if it.kind ~= "epoch" then ok_kind = false end
        end
        check(ok_kind, "memory recall kind narrows to epoch")

        -- 工作记忆：会话级隔离；目录级 /agent/working（wake 等运行态）不进 recall
        mem:remember_working("wtask", "s1 的临时任务 zebra", nil, "s1")
        mem:put("/agent/working", "wake", { runs = 9, last_answer = "zebra wake" }, 0)
        local w1 = mem:recall("zebra", 10, { session_id = "s1" })
        local w2 = mem:recall("zebra", 10, { session_id = "s2" })
        local function has(items, sub)
            for _, it in ipairs(items) do
                if it.key:find(sub, 1, true) then return true end
            end
            return false
        end
        check(has(w1, "/agent/session/s1/working/wtask"), "working session scoped")
        check(not has(w2, "/agent/session/s1/working/"), "working no cross session")
        check(not has(w1, "/agent/working/"), "working runtime state not injected")
        check(not has(w2, "/agent/working/"), "working runtime state not injected (s2)")
        check(#mem:recall("alpha", 10, { session_id = "s2" }) >= 1,
            "memory session include")
        local sm, max_turn = mem:session_messages("s2", 10)
        check(#sm == 2 and sm[1].content == "alpha two"
            and sm[2].content == "answer two", "memory session messages")
        check(max_turn == 1, "memory session max turn")
        local list = mem:list_sessions("/proj", 5)
        check(#list == 2, "memory list sessions")

        -- 召回白名单：原始 transcript（/<sid>/msg/<seq>）和 <sid>/meta 不进 prompt。
        -- 旧行为会把 msg 的原始 JSON 当文本拼进记忆块，一条就吃掉整个字符预算。
        mem:ensure_session("s3", "/proj", "m")
        -- 真实 transcript 就是 session.lua append 写下的 /<sid>/msg/<seq> 原始 JSON；
        -- 直接写一条，避免白名单断言在「没有 msg 键」时空转成永真。
        mem:put("/agent/session", "s3/msg/00000001",
            { role = "user", content = "needle raw transcript" }, 0)
        mem:put("/agent/session", "s3/msg/00000002",
            { role = "assistant", content = "needle raw assistant" }, 0)
        mem:put("/agent/session", "s3/msg/00000003",
            { role = "tool", content = "needle raw tool output" }, 0)
        for i = 1, 4 do
            mem:remember_turn("s3", i, "needle question " .. i, "needle answer " .. i)
        end
        local ml = mem:recall("needle", 20)
        local msg_leak, meta_leak, no_kind, bad_text, turns, raw_user = false, false, false, false, 0, false
        for _, it in ipairs(ml) do
            if it.key:find("/msg/", 1, true) then
                if it.kind == "user" and it.text == "needle raw transcript" then
                    raw_user = true
                else
                    msg_leak = true
                end
            end
            if it.key:find("/meta", 1, true) then meta_leak = true end
            if not it.kind then no_kind = true end
            if it.text:find('{"role"', 1, true) or it.text:find('"content"', 1, true) then
                bad_text = true
            end
            if it.kind == "turn" then turns = turns + 1 end
        end
        check(not msg_leak, "recall whitelist: non-user raw transcript not injected")
        check(raw_user, "recall whitelist: user transcript preserved")
        check(not meta_leak, "recall whitelist: session meta not injected")
        check(not no_kind, "recall whitelist: every item tagged with kind")
        check(not bad_text, "recall whitelist: no raw json in item text")
        check(turns <= 2, "recall budget: at most 2 turns")

        -- 显式 recall（transcript=true）必须能翻 assistant/tool 原文：hard_window
        -- 丢消息时给的提示就是「用 recall 捞」，捞不回来等于一句空话。
        local tr = mem:recall("needle", 20, { session_id = "s3", transcript = true })
        local got_a, got_t = false, false
        for _, it in ipairs(tr) do
            if it.key:find("/msg/", 1, true) and it.kind == "trunc" then
                if it.text:find("needle raw assistant", 1, true) then got_a = true end
                if it.text:find("needle raw tool", 1, true) then got_t = true end
            end
        end
        check(got_a and got_t, "recall transcript: assistant/tool retrievable when asked")
        -- 截断：落盘的 tool 结果可能 8KB，显式召回只回头部，否则 3 条就顶满窗口。
        mem:put("/agent/session", "s3/msg/00000009",
            { role = "tool", content = "needle-longhead " .. string.rep("x", 5000) }, 0)
        local clipped = false
        for _, it in ipairs(mem:recall("needle-longhead", 20,
            { session_id = "s3", transcript = true })) do
            if it.text:find("needle-longhead", 1, true) and #it.text <= 1300 then clipped = true end
        end
        check(clipped, "recall transcript: long tool output clipped")

        -- 加权评分：事实(tag 命中高权重)排在轮次之前，轮次不再挤满记忆块。
        mem:remember_fact("needle-fact", "needle canonical fact text", { "needle" })
        mem:remember_turn("s3", 5, "needle", "needle")
        local wl = mem:recall("needle", 20)
        local first_fact = nil
        for i, it in ipairs(wl) do
            if it.kind == "fact" then first_fact = i break end
        end
        check(first_fact ~= nil and first_fact < 4, "recall weight: fact ranks before turns")
        check(mem:get("/agent/knowledge", "needle-fact") ~= nil, "recall weight: fact stored")

        -- 不可解析的 JSON（写一半 / 二进制尾巴）必须跳过，不能当文本注入。
        local fcache = require("ffi.cache")
        fcache.set(mem.h, "/agent/knowledge/broken-needle", '{"c":"needle half",', 0)
        local broken_seen, broken_raw = false, false
        for _, it in ipairs(mem:recall("needle", 20)) do
            if it.key:find("broken-needle", 1, true) then
                broken_seen = true
                broken_raw = it.text:find('{"c"', 1, true) ~= nil
            end
        end
        check(not broken_seen and not broken_raw, "recall: unparseable entry skipped")

        check(mem:session_meta("s1").title == "hello", "memory session meta")
        check(#mem:list_sessions("/other", 5) == 0, "memory list sessions cwd")
        local st = mem:stats()
        check(st.count and st.count >= 2, "memory stats")

        -- 召回计数落盘：`lite state` 是另一个 readonly 进程，读不到运行中实例
        -- 的内存，只能看 /agent/working/recall_stat 这份快照——它没写，观测量就是 0。
        mem:flush_recall_stat(true)
        local rs = mem:get("/agent/working", "recall_stat")
        check(type(rs) == "table" and (tonumber(rs.calls) or 0) > 0,
            "recall stat: flushed to working")
        check(rs.calls == st.recall_calls and rs.injected == st.recall_injected
            and rs.dropped == st.recall_dropped and rs.skipped == st.recall_skipped,
            "recall stat: matches in-process counters")
        check((tonumber(rs.pid) or 0) > 0 and (tonumber(rs.ts) or 0) > 0,
            "recall stat: carries pid/ts")
        -- readonly 抢不到锁时一次都不能写：否则「谁在写」这件事就说不清了。
        local ro = Memory.new({ dir = dir, max_mb = 32, readonly = true })
        check(ro ~= nil, "recall stat: readonly open")
        if ro then
            local before = ro:get("/agent/working", "recall_stat")
            ro.stat = { calls = 99, injected = 99 }
            check(ro:flush_recall_stat(true) == false, "recall stat: readonly never writes")
            local after = ro:get("/agent/working", "recall_stat")
            check(type(after) == "table"
                and (tonumber(after.injected) or 0) == (tonumber(before.injected) or 0),
                "recall stat: readonly leaves disk copy intact")
            ro:close()
        end
        mem:close()

        local mem2 = Memory.new({ dir = dir, max_mb = 32 })
        check(mem2 ~= nil, "memory reopen")
        if mem2 then
            check(mem2:get("/agent/knowledge", "cpp") ~= nil, "memory persist")
            mem2:close()
        end

        -- usage 落盘：进程一退，"这一晚发了多少请求、前缀命中多少"就没了。
        -- 只存累计值 + 上一轮 prompt，重开进程要能原样接回来。
        local memU = Memory.new({ dir = dir, max_mb = 32 })
        check(memU ~= nil, "usage: reopen for persist")
        if memU then
            check(memU:load_usage("s9") == nil, "usage: absent before save")
            local uok = memU:save_usage("s9", {
                requests = 12, prompt = 34000, completion = 900,
                cache_hit = 30000, cache_miss = 4000,
                prefix_hit = 29000, prefix_denom = 30000,
                last = { prompt = 2800, reuse = 0.98 },
            })
            check(uok == true, "usage: save writes")
            memU:close()
        end

        local memU2 = Memory.new({ dir = dir, max_mb = 32 })
        local u = memU2 and memU2:load_usage("s9")
        check(type(u) == "table" and u.requests == 12 and u.prompt == 34000
            and u.cache_hit == 30000 and u.last_prompt == 2800,
            "usage: survives reopen")

        -- 装回 context：累计值原样接回，last 只留上一轮 prompt 当分母。
        local Uctx = require("context")
        local c = Uctx.new({ api_key = "x" })
        c.session.id = "s9"
        check(c:restore_usage(u) == true, "usage: restore ok")
        check(c.session.usage.requests == 12 and c.session.usage.prompt == 34000,
            "usage: restore cumulative")
        check(c.session.usage.last and c.session.usage.last.prompt == 2800
            and c.session.usage.last.restored == true,
            "usage: restore keeps prev prompt")
        -- 接回后第一个请求就能算可复用前缀，不必两轮暖场：分母 += min(2800, 3000)。
        local denom0 = c.session.usage.prefix_denom
        check(denom0 == 30000, "usage: restore keeps cumulative prefix denom")
        c:add_usage({ prompt = 3000, cache_hit = 2700, cache_miss = 300 })
        check(c.session.usage.prefix_denom - denom0 == 2800,
            "usage: restored prev feeds denom")
        check(c.session.usage.last.prev_prompt == 2800, "usage: restored prev is visible")
        -- nil = 清空（切到新会话时不能带着别的会话的账）
        check(c:restore_usage(nil) == true, "usage: restore nil ok")
        check(c.session.usage.requests == 0 and c.session.usage.last == nil,
            "usage: restore nil clears")
        if memU2 then memU2:close() end

        local mem3 = Memory.new({ dir = dir, max_mb = 32 })
        local Tools = require("core.tools")
        local t = Tools.new({ cwd = dir, memory = mem3 })
        local rr = t:execute("remember", { key = "py", content = "asyncio", tags = { "python" } })
        check(rr:find("remembered", 1, true) ~= nil, "tools remember")
        local rc = t:execute("recall", { query = "asyncio" })
        check(rc:find("asyncio", 1, true) ~= nil, "tools recall")

        -- history ≠ recall：recall 按关键词打分（无时序），history 必须按 seq 原序。
        -- 用「倒序关键词」故意的内容：如果实现退化成关键词召回，顺序立刻乱。
        mem3:ensure_session("hist1")
        for i = 1, 6 do
            mem3:put("/agent/session", string.format("hist1/msg/%08d", i), {
                role = (i % 2 == 1) and "user" or "assistant",
                content = "第" .. i .. "条",
                ts = 1700000000 + i * 60,
            }, 0)
        end
        mem3:put("/agent/session", "hist1/meta",
            { id = "hist1", messages = 6, turns = 0 }, 0)

        local rh = t:execute("history", { session_id = "hist1", limit = 3 })
        local q4, q6 = rh:find("第4条", 1, true), rh:find("第6条", 1, true)
        check(q4 and q6 and q4 < q6, "tools history: 按 seq 正序，给最近 3 条")
        check(rh:find("第3条", 1, true) == nil, "tools history: limit 之外的不返回")
        check(rh:find("#4", 1, true) and rh:find("#6", 1, true), "tools history: 带 seq")
        check(rh:find("%d%d%-%d%d %d%d:%d%d") ~= nil, "tools history: 带 ts")
        local ro = t:execute("history", { session_id = "hist1", limit = 2, offset = 4 })
        local p1, p2 = ro:find("第1条", 1, true), ro:find("第2条", 1, true)
        check(p1 and p2 and p1 < p2 and not ro:find("第6条", 1, true),
            "tools history: offset 往前翻")
        local ru = t:execute("history", { session_id = "hist1", limit = 2, role = "assistant" })
        check(ru:find("第4条", 1, true) and ru:find("第6条", 1, true)
            and not ru:find("第5条", 1, true), "tools history: role 过滤")
        local rn = t:execute("history", { session_id = "nope-none" })
        check(rn:find("no history", 1, true) ~= nil, "tools history: 空会话不报错")
        mem3:close()
    end

    -- 头部损坏自愈：mem.bin 的 magic 被写坏时，backup 后以空库启动，而不是硬失败。
    do
        local dir = dir .. "-corrupt"
        os.execute("mkdir -p " .. shq(dir))
        local mem = Memory.new({ dir = dir, max_mb = 32 })
        check(mem ~= nil, "corrupt: seed open")
        if mem then
            mem:remember_fact("keep", "should be backed up", { "t" })
            mem:close()
        end
        local f = assert(io.open(dir .. "/mem.bin", "r+b"))
        f:seek("set", 0)
        f:write("XXXX")
        f:close()

        local healed = Memory.new({ dir = dir, max_mb = 32 })
        check(healed ~= nil, "corrupt: mem.bin header self-heals on open")
        if healed then
            check(healed:get("/agent/knowledge", "keep") == nil, "corrupt: starts empty")
            healed:remember_fact("after", "works again", { "t" })
            check(healed:get("/agent/knowledge", "after") ~= nil, "corrupt: writable after heal")
            healed:close()
        end
        check(os.execute("ls " .. shq(dir) .. " | grep -q 'mem.bin.corrupt-'") == 0
            or os.execute("ls " .. shq(dir) .. " | grep -q 'mem.bin.corrupt-'") == true,
            "corrupt: backup file kept")
        os.execute("rm -rf " .. shq(dir))
    end

    -- 陈旧索引自愈：mem.idx 里的哈希节点指向已被覆盖（标记 DELETED）的条目时，
    -- 必须丢弃索引并按 pool 重建，而不是让 cache_get 返回 nil —— 这是记忆链断裂的根因。
    do
        local dir = dir .. "-staleidx"
        os.execute("mkdir -p " .. shq(dir))
        local mem = Memory.new({ dir = dir, max_mb = 32 })
        check(mem ~= nil, "staleidx: seed open")
        if mem then
            mem:remember_fact("keep", "v1", { "t" })
            mem:close()
        end
        local sf = io.open(dir .. "/mem.idx", "rb")
        local stale = sf and sf:read("*a") or ""
        if sf then sf:close() end
        check(#stale > 0, "staleidx: index file written")

        local mem2 = Memory.new({ dir = dir, max_mb = 32 })
        check(mem2 ~= nil, "staleidx: reopen for overwrite")
        if mem2 then
            mem2:remember_fact("keep", "v2", { "t" })
            mem2:close()
        end
        local wf = assert(io.open(dir .. "/mem.idx", "wb"))
        wf:write(stale)
        wf:close()

        local mem3 = Memory.new({ dir = dir, max_mb = 32 })
        check(mem3 ~= nil, "staleidx: reopen over stale index")
        if mem3 then
            local v = mem3:get("/agent/knowledge", "keep")
            check(v ~= nil, "staleidx: stale index discarded, entry readable")
            if v then
                check(v.c == "v2", "staleidx: rebuilt entry carries latest value")
            end
            mem3:close()
        end
        os.execute("rm -rf " .. shq(dir))
    end

    os.execute("rm -rf " .. shq(dir))

    -- 降级 readonly 后要能自愈：旧的另一个实例退出、锁空出来，
    -- 下一次写操作应重抢成功，而不是像旧版那样锁死到重启。
    local dir2 = os.tmpname()
    os.remove(dir2)
    os.execute("mkdir -p " .. shq(dir2))
    local owner = Memory.new({ dir = dir2, max_mb = 32 })
    local waiter = Memory.new({ dir = dir2, max_mb = 32, lock_retry_ms = 0 })
    check(owner ~= nil and waiter ~= nil and waiter.lock_busy == true and waiter.readonly == true,
        "reclaim: waiter degrades while lock held")
    local rok, rerr = waiter:put("/agent/knowledge", "k", { c = 1 })
    check(rok == false and tostring(rerr):find("readonly", 1, true) ~= nil,
        "reclaim: write refused with reason while busy")
    check(waiter:reclaim() == false, "reclaim: returns false while lock still held")
    owner:close()   -- 释放锁，模拟残留实例退出
    check(waiter:put("/agent/knowledge", "k", { c = 2 }) == true,
        "reclaim: write succeeds after owner exits")
    check(waiter.readonly == false and waiter.lock_busy == false and waiter.reclaimed == 1,
        "reclaim: instance upgraded to writable")
    local rv = waiter:get("/agent/knowledge", "k")
    check(rv ~= nil and rv.c == 2, "reclaim: write after reclaim is readable")
    check(waiter:del("/agent/knowledge", "k") == true, "reclaim: delete works after reclaim")
    waiter:close()

    -- 节流：锁一直被占时，连续写不该每次都去 open+flock
    local owner2 = Memory.new({ dir = dir2, max_mb = 32 })
    local slow = Memory.new({ dir = dir2, max_mb = 32, lock_retry_ms = 60000 })
    check(slow ~= nil and slow.lock_busy == true, "reclaim: throttled instance degrades")
    slow:put("/agent/knowledge", "t", { c = 1 })
    local after_first = slow.lock_retry_at
    slow:put("/agent/knowledge", "t", { c = 2 })
    check(after_first ~= nil and slow.lock_retry_at == after_first,
        "reclaim: retries throttled within window")
    if owner2 then owner2:close() end
    if slow then slow:close() end
    os.execute("rm -rf " .. shq(dir2))

    -- 锁的持有者要能指名道姓：抢不到锁的一方拿到的必须是"pid N (comm)"，
    -- 而不是一句 "another lite holds mem.lock"；诊断命令还要能探到锁空没空。
    local dir3 = os.tmpname()
    os.remove(dir3)
    os.execute("mkdir -p " .. shq(dir3))
    local ffi = require("ffi")
    local self_pid = ffi.C.getpid()
    local holder = Memory.new({ dir = dir3, max_mb = 32 })
    check(holder ~= nil and holder.readonly == false, "lock owner: writable instance starts")
    local own = holder:owner()
    check(own ~= nil and own.pid == self_pid, "lock owner: pid written to mem.lock")
    check(own.alive == true and own.comm ~= nil and #own.comm > 0,
        "lock owner: comm resolved from /proc")

    local st = holder:status()
    check(st.writable == true and st.free == false and st.readonly == false,
        "lock owner: own status is writable/self-held")

    local other = Memory.new({ dir = dir3, max_mb = 32, lock_retry_ms = 60000 })
    local ost = other:status()
    check(ost.lock_busy == true and ost.readonly == true and ost.writable == false,
        "lock owner: blocked instance reports readonly")
    check(ost.free == false and ost.lock and ost.lock.pid == self_pid,
        "lock owner: blocked instance names the holder pid")
    local msg = Memory.lock_message(ost.dir, ost.lock)
    check(msg:find("pid " .. self_pid, 1, true) ~= nil, "lock owner: message carries pid")
    local _, perr = other:put("/agent/knowledge", "z", { c = 1 })
    check(tostring(perr):find("pid " .. self_pid, 1, true) ~= nil,
        "lock owner: write refusal names the holder")
    check(other:status().write_failures >= 1, "lock owner: dropped writes counted")

    -- 只读诊断实例（不抢锁）也要能看出锁空没空
    local diag = Memory.new({ dir = dir3, max_mb = 32, readonly = true })
    local dst = diag:status()
    check(dst.free == false and dst.lock and dst.lock.pid == self_pid,
        "lock owner: readonly probe sees busy lock")
    holder:close()
    local dst2 = diag:status()
    check(dst2.free == true, "lock owner: readonly probe sees free lock after close")
    diag:close()
    other:close()
    os.execute("rm -rf " .. shq(dir3))
end

-- native image resize
do
    local Image = require("ffi.image")
    if Image.available() then
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p " .. shq(dir))
        local function unhex(s)
            return (s:gsub("..", function(h) return string.char(tonumber(h, 16)) end))
        end
        local png_hex = "89504e470d0a1a0a0000000d49484452000000040000000208060000007fa87d630000001349444154789c63e41291fbcf80049818d0000025b4013f4c5aa1c90000000049454e44ae426082"
        local f = assert(io.open(dir .. "/in.png", "wb"))
        f:write(unhex(png_hex))
        f:close()

        local Tools = require("core.tools")
        local t = Tools.new({ cwd = dir })
        local out = t:execute("resize", { path = "in.png", width = 2, height = 1, force = true, output = "out.png" })
        check(out:find("resized", 1, true) ~= nil, "tools resize png")
        local of = io.open(dir .. "/out.png", "rb")
        local png = of and of:read("*a") or ""
        if of then of:close() end
        local w = #png >= 24 and (png:byte(17) * 16777216 + png:byte(18) * 65536 + png:byte(19) * 256 + png:byte(20)) or 0
        local h = #png >= 24 and (png:byte(21) * 16777216 + png:byte(22) * 65536 + png:byte(23) * 256 + png:byte(24)) or 0
        check(w == 2 and h == 1, "tools resize png size")

        local aspect = t:execute("resize", { path = "in.png", width = 2, output = "aspect.png" })
        check(aspect:find("resized", 1, true) ~= nil, "tools resize aspect")
        local af = io.open(dir .. "/aspect.png", "rb")
        local apng = af and af:read("*a") or ""
        if af then af:close() end
        local aw = #apng >= 24 and (apng:byte(17) * 16777216 + apng:byte(18) * 65536 + apng:byte(19) * 256 + apng:byte(20)) or 0
        local ah = #apng >= 24 and (apng:byte(21) * 16777216 + apng:byte(22) * 65536 + apng:byte(23) * 256 + apng:byte(24)) or 0
        check(aw == 2 and ah == 1, "tools resize aspect size")

        -- 临时目录（截图默认落点）可读可写：输入在 /tmp，产物也留在同处，不搬回仓库
        local outside = dir .. "-ext.png"
        local ef = assert(io.open(outside, "wb"))
        ef:write(unhex(png_hex))
        ef:close()
        local ext = t:execute("resize", { path = outside, width = 2 })
        check(ext:find("resized", 1, true) ~= nil, "tools resize temp input")
        check(ext:find(dir .. "-ext-2xauto.png", 1, true) ~= nil,
            "tools resize temp output stays in temp")
        os.remove(outside)
        os.remove(dir .. "-ext-2xauto.png")

        -- 白名单外的路径仍然拒绝（workspace 与 /tmp 之外）
        local denied = t:execute("resize", { path = "in.png", width = 2, output = "/etc/lite-x.png" })
        check(denied:find("error:", 1, true) ~= nil, "tools resize rejects outside path")

        local jpg = t:execute("resize", { path = "in.png", width = 2, height = 1, force = true, output = "out.jpg" })
        check(jpg:find("resized", 1, true) ~= nil, "tools resize jpeg encode")
        local jf = io.open(dir .. "/out.jpg", "rb")
        local jhead = jf and jf:read(3) or ""
        if jf then jf:close() end
        check(jhead:byte(1) == 0xFF and jhead:byte(2) == 0xD8 and jhead:byte(3) == 0xFF,
            "tools resize jpeg magic")
        local jpg2 = t:execute("resize", { path = "out.jpg", width = 4, height = 2, force = true, output = "out2.jpg" })
        check(jpg2:find("resized", 1, true) ~= nil, "tools resize jpeg decode")

        local webp = t:execute("resize", { path = "in.png", width = 2, height = 1, force = true, output = "out.webp" })
        check(webp:find("resized", 1, true) ~= nil, "tools resize webp encode")
        local wf = io.open(dir .. "/out.webp", "rb")
        local whead = wf and wf:read(12) or ""
        if wf then wf:close() end
        check(whead:sub(1, 4) == "RIFF" and whead:sub(9, 12) == "WEBP", "tools resize webp magic")
        local webp2 = t:execute("resize", { path = "out.webp", width = 4, height = 2, force = true, output = "out2.webp" })
        check(webp2:find("resized", 1, true) ~= nil, "tools resize webp decode")

        os.execute("rm -rf " .. shq(dir))
    else
        print("SKIP native image resize (liblite_image not built)")
    end
end

-- lua hot reload
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Tools = require("core.tools")
    local Prompt = require("core.prompt")
    local t = Tools.new({ cwd = dir })
    t.image_native = { old = true }
    local agent = {
        tools = t,
        prompt = Prompt,
        system_prompt = function() return "reloaded system" end,
    }
    local ctx = { session = { messages = { { role = "system", content = "old" } } } }
    local ok, err = require("core.reload").lua(agent, ctx)
    check(ok, "reload lua: " .. tostring(err))
    check(type(t.schemas) == "function", "reload tools methods")
    check(t.image_native == nil, "reload clears image cache")
    check(agent.prompt == require("core.prompt"), "reload prompt module")
    check(ctx.session.messages[1].content == "reloaded system", "reload system prompt")
    os.execute("rm -rf " .. shq(dir))
end

-- read image from temp dir
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local function unhex(h)
        return (h:gsub("..", function(c) return string.char(tonumber(c, 16)) end))
    end
    local png_hex = "89504e470d0a1a0a0000000d49484452000000040000000208060000007fa87d630000001349444154789c63e41291fbcf80049818d0000025b4013f4c5aa1c90000000049454e44ae426082"
    local img = os.tmpname()
    local f = assert(io.open(img, "wb"))
    f:write(unhex(png_hex))
    f:close()
    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })
    local out = t:read(img)
    check(out:find("Image read", 1, true) ~= nil, "read temp image")
    local att = t:take_attachment()
    check(att and att.mime == "image/png", "read temp image attachment")
    local txt = img .. ".txt"
    local tf = io.open(txt, "wb")
    tf:write("outside")
    tf:close()
    local denied = t:read(txt)
    check(denied:find("outside workspace", 1, true) ~= nil, "read temp text denied")
    os.remove(img)
    os.remove(txt)
    os.execute("rm -rf " .. shq(dir))
end

-- OCR JSON 容错：libocr 把识别文本原样拼进 JSON，文本里的裸引号会让整串非法
do
    local OCR = require("ffi.ocr")
    local bad = '[{"x":1,"y":2,"w":3,"h":4,"text":"a"},'
        .. '{"x":448,"y":1320,"w":5,"h":3,"text":"*"""},'
        .. '{"x":469,"y":1320,"w":7,"h":4,"text":"""},'
        .. '{"x":193,"y":1347,"w":111,"h":9,"text":"月江"}]'
    local boxes = OCR.parse(bad)
    check(#boxes == 4, "ocr parse salvages malformed quotes")
    check(boxes[2] and boxes[2].text:find('"', 1, true) ~= nil, "ocr parse keeps quote inside text")
    check(boxes[4] and boxes[4].text == "月江" and boxes[4].w == 111, "ocr parse keeps trailing box")
    check(#OCR.parse('[{"x":1,"y":2,"w":3,"h":4,"text":"ok"}]') == 1, "ocr parse plain json")
    -- 兜底路径要还原 JSON 转义：正常走 cjson 时它已解好，salvage 拿到的还是原始字节
    local esc = OCR.parse('[{"x":1,"y":2,"w":3,"h":4,"text":"*" \\"q\\" \\u000a end"}]')
    check(esc[1] and esc[1].text == '*" "q" \n end', "ocr salvage unescapes quote and \\u")
    -- 文本里真有一对反斜杠时单趟扫描才对：`\\u0041` 是字面量，不是 `A`
    local lit = OCR.parse('[{"x":1,"y":2,"w":3,"h":4,"text":"*" C:\\\\u0041"}]')
    check(lit[1] and lit[1].text == '*" C:\\u0041', "ocr salvage keeps literal backslash-u")
    -- 布局发现（开发机 third_party/ + /data/models，盒子 /opt/desktop/{lib,models}）：
    -- 不加载 .so，只查 paths() 的自洽性 —— 找到的 lib 必须真存在，models 必须带尾斜杠。
    local p = OCR.paths()
    check(type(p) == "table" and type(p.desktop) == "string", "ocr paths shape")
    if p.lib then
        local f = io.open(p.lib, "rb")
        check(f ~= nil, "ocr paths lib exists")
        if f then f:close() end
    end
    if p.models then
        check(p.models:sub(-1) == "/", "ocr paths models has trailing slash")
    end
end

-- OCR (optional system PP-OCRv4)
do
    -- 仓库不再带示例图（testdata/ 已删）；要跑这组就自己给一张带字的 PNG：
    --   LITE_OCR_SAMPLE=/path/ocr.png ./tools/test.sh
    local sample = os.getenv("LITE_OCR_SAMPLE")
    local sf = sample and io.open(sample, "rb")
    local OCR = require("ffi.ocr")
    local ready = OCR.ready()
    local img, dir
    if sf and ready then
        local bytes = sf:read("*a")
        sf:close()
        img = os.tmpname() .. ".png"
        local f = assert(io.open(img, "wb"))
        f:write(bytes)
        f:close()
        dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p " .. shq(dir))
        local Tools = require("core.tools")
        local t = Tools.new({ cwd = dir })
        local out = t:execute("ocr", { path = img })
        check(#out > 20 and (out:find("Wordcard", 1, true) ~= nil or out:find("时代", 1, true) ~= nil),
            "tools ocr")
        local with_boxes = t:execute("ocr", { path = img, boxes = true })
        check(with_boxes:find('"x"', 1, true) ~= nil, "tools ocr boxes")
    else
        if sf then sf:close() end
        print("SKIP tools ocr image checks (give LITE_OCR_SAMPLE=/path/shot.png)")
    end

    -- 下面这些只依赖 onnxruntime + 模型，与样张无关
    if ready then
        -- 初始化不应把 ONNX Runtime 的 CUDA 缺库报错漏到进程输出里。
        -- 随包只有 CPU 版 onnxruntime，回退是预期行为；那几行红色 ERROR 会
        -- 被误读成「OCR 坏了」。噪声在进程流（libocr 写 stdout，ORT 写 stderr），
        -- 所以必须开子进程抓 2>&1，不能只检查工具返回值。
        do
            local root = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/.."
            local script = root .. "/../ocr_quiet_probe.lua"
            local sf2 = io.open(script, "w")
            if sf2 then
                sf2:write(string.format([[
package.path = %q .. "/lua/?.lua;" .. %q .. "/lua/?/init.lua;" .. package.path
local ok = require("ffi.ocr").ready()
io.write(ok and "READY\n" or "NOTREADY\n")
]], root, root))
                sf2:close()
                local h = io.popen(shq(root .. "/tools/lite-lua") .. " " .. shq(script) .. " 2>&1")
                local text = h and h:read("*a") or ""
                if h then h:close() end
                os.remove(script)
                check(text:find("READY", 1, true) ~= nil, "ocr init succeeds in subprocess")
                local noisy = text:find("ONNXRuntimeError", 1, true)
                    or text:find("provider_bridge_ort", 1, true)
                    or text:find("libonnxruntime_providers_cuda", 1, true)
                    or text:find("Failed to load shared library", 1, true)
                check(not noisy, "ocr init quiet on missing CUDA provider")

                -- backend 行必须与实测一致：链接了 CUDA provider 就不能还报 CPU
                if text:find("CUDA enabled", 1, true) then
                    check(text:find("backend: CUDA", 1, true) ~= nil,
                        "ocr backend line says CUDA when CUDA enabled")
                else
                    check(text:find("backend: CPU", 1, true) ~= nil,
                        "ocr backend line says CPU when CUDA unavailable")
                end
            end

            -- ort_link.sh 默认 CPU 优先：OCR 只需 CPU，GPU 版会挂 CUDA EP
            do
                local f = io.open(root .. "/tools/ort_link.sh", "r")
                local txt = f and f:read("*a") or ""
                if f then f:close() end
                check(txt:find("LITE_ORT_PREFER", 1, true) ~= nil,
                    "ort_link.sh exposes CPU/GPU preference")
                check(txt:find("providers_cuda", 1, true) ~= nil
                    and txt:find("ort_variant", 1, true) ~= nil,
                    "ort_link.sh classifies CPU vs GPU variant")
                check(txt:find("libonnxruntime.so.1.%%*", 1, true) ~= nil
                    or txt:find("libonnxruntime.so.1.", 1, true) ~= nil,
                    "ort_link.sh handles pip layout (no .so.1 symlink)")
                -- 「有 GPU 用 GPU、没有用 CPU」：auto 策略 + GPU 可用性探测
                check(txt:find("auto", 1, true) ~= nil
                    and txt:find("resolve_prefer", 1, true) ~= nil,
                    "ort_link.sh supports auto preference")
                check(txt:find("gpu_usable", 1, true) ~= nil
                    and txt:find("nvidia-smi", 1, true) ~= nil,
                    "ort_link.sh probes GPU usability")
                -- 选 CPU 时必须摘掉 provider，否则运行时仍会挂 CUDA EP
                check(txt:find("rm -f \"$PROVIDER\"", 1, true) ~= nil,
                    "ort_link.sh detaches CUDA provider for cpu mode")
                -- 「自己下载部署、拷到 dist」：copy 是真拷贝，models 是拷模型
                check(txt:find("copy)", 1, true) ~= nil
                    and txt:find("cp -f", 1, true) ~= nil,
                    "ort_link.sh can copy (not just symlink) into lib/")
                check(txt:find("install_models", 1, true) ~= nil
                    and txt:find("ppocr_keys_v1.txt", 1, true) ~= nil,
                    "ort_link.sh deploys OCR models")
                check(txt:find("paddleocr.bj.bcebos.com", 1, true) ~= nil,
                    "ort_link.sh tells where to download models")
            end

            -- README 依赖章节必须说清：默认不打包 + 自己下载部署 + 拷到 dist
            do
                local f = io.open(root .. "/README.md", "r")
                local txt = f and f:read("*a") or ""
                if f then f:close() end
                check(txt:find("默认不打包", 1, true) ~= nil,
                    "README says optional parts are not packaged")
                check(txt:find("models/ocr/", 1, true) ~= nil,
                    "README tells where to put OCR models")
                check(txt:find("ort_link.sh copy", 1, true) ~= nil,
                    "README tells how to deploy onnxruntime into dist")
                check(txt:find("329 MB", 1, true) ~= nil
                    or txt:find("329MB", 1, true) ~= nil,
                    "README documents the 329MB CUDA provider cost")
            end

            -- CUDA provider 走软链接，不打包；实体文件会膨胀 tarball
            do
                local pkg = io.open(root .. "/tools/package.sh", "r")
                local script = pkg and pkg:read("*a") or ""
                if pkg then pkg:close() end
                check(script:find("providers_cuda", 1, true) ~= nil
                    and script:find("continue", 1, true) ~= nil,
                    "package.sh skips CUDA provider")
                -- onnxruntime 核心库 25MB，占包一半；默认不打包，靠 ort_link.sh 接
                check(script:find("libonnxruntime.so.1", 1, true) ~= nil,
                    "package.sh is aware of onnxruntime core lib")
                check(script:find("LITE_DIST_WITH_ORT", 1, true) ~= nil,
                    "package.sh has escape hatch for bundling ORT")
                check(script:find("ORT_VERSION", 1, true) ~= nil,
                    "package.sh records required ORT version")
                -- OCR 模型 14.8MB、可选能力，默认也不随包
                check(script:find("LITE_DIST_WITH_OCR", 1, true) ~= nil,
                    "package.sh has escape hatch for bundling OCR models")
            end
        end
    else
        print("SKIP tools ocr init/packaging checks (onnxruntime or models missing)")
    end
    if img then os.remove(img) end
    if dir then os.execute("rm -rf " .. shq(dir)) end
end

-- OCR 可选性：模型缺失时报错必须可操作，不能是 cdata NULL；
-- 且其余工具不受影响（dist 默认不带模型）
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local root = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/.."
    local script = dir .. "/probe.lua"
    local f = assert(io.open(script, "w"))
    f:write(string.format([[
package.path = %q .. "/lua/?.lua;" .. %q .. "/lua/?/init.lua;" .. package.path
local OCR = require("ffi.ocr")
local ok, err = OCR.ready()
if ok then io.write("READY\n") else io.write("ERR " .. tostring(err) .. "\n") end
]], root, root))
    f:close()

    local h = io.popen("env LITE_OCR_MODELS=/nonexistent/missing LITE_ROOT="
        .. shq(root) .. " " .. shq(root .. "/tools/lite-lua") .. " " .. shq(script)
        .. " 2>&1")
    local text = h and h:read("*a") or ""
    if h then h:close() end
    os.remove(script)
    os.execute("rm -rf " .. shq(dir))

    check(text:find("ERR", 1, true) ~= nil, "ocr missing models reports error")
    check(text:find("optional", 1, true) ~= nil,
        "ocr missing models hint says optional")
    check(text:find("cdata", 1, true) == nil,
        "ocr missing models does not leak cdata NULL")
end

-- X11 capture (only with a live display)
do
    local display = os.getenv("DISPLAY")
    if display and display ~= "" then
        local ok, x11 = pcall(require, "x11")
        if ok then
            local img = os.tmpname() .. ".png"
            local captured, err = x11.capture_screen(img)
            check(captured, "x11 capture: " .. tostring(err))
            local f = io.open(img, "rb")
            local head = f and f:read(8) or ""
            if f then f:close() end
            check(head == "\137PNG\13\10\26\10", "x11 capture png")
            os.remove(img)

            -- 窗口定位：字段齐全 + 多匹配不静默挑一个
            local wins = x11.windows()
            check(#wins > 0, "x11 windows non-empty")
            local has_meta = false
            for _, w in ipairs(wins) do
                if w.class ~= nil or w.pid ~= nil then has_meta = true end
            end
            check(has_meta, "x11 windows carry class/pid")

            local act = x11.resolve({ active = true })
            check(act ~= nil, "x11 resolve active")
            if act then
                check(act.viewable == true, "x11 resolved window viewable")
            end
            local none, cand = x11.resolve({ class = "__no_such_class__" })
            check(none == nil and #cand == 0, "x11 resolve unknown class empty")
            -- 用一个必然多匹配的查询：所有可 view 的窗口
            local multi, list = x11.resolve({ viewable = true })
            if #wins > 1 then
                check(multi == nil and #list >= 1, "x11 resolve ambiguous returns candidates")
            end
        else
            print("SKIP x11 capture (module unavailable)")
        end
    else
        print("SKIP x11 capture (no DISPLAY)")
    end
end

-- native helper build/run
do
    local has_cc = os.execute("command -v cc >/dev/null 2>&1") == 0
    if has_cc then
        local dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p " .. shq(dir))
        local Tools = require("core.tools")
        local t = Tools.new({ cwd = dir })
        local code = [[
#include <stdlib.h>
#include <stdio.h>
char *lite_helper(const char *input) {
    char *out = malloc(128);
    snprintf(out, 128, "native:%s", input ? input : "");
    return out;
}
void lite_helper_free(char *p) { free(p); }
]]
        local built = t:execute("native", { action = "build", name = "echo", code = code })
        check(built:find("built native helper", 1, true) ~= nil, "native build")
        local ran = t:execute("native", { action = "run", name = "echo", input = "x" })
        check(ran == "native:x", "native run")
        local listed = t:execute("native", { action = "list" })
        check(listed:find("echo.c", 1, true) ~= nil, "native list")
        local bad = t:execute("native", { action = "run", name = "missing" })
        check(bad:find("not built", 1, true) ~= nil, "native missing")
        local traversal = t:execute("native", { action = "run", name = "../escape" })
        check(traversal:find("invalid helper name", 1, true) ~= nil, "native name guard")

        local lua_code = [[
local M = {}
function M.run(args, env)
    return env.call("echo", args.value or "")
end
return M
]]
        local wrapped = t:execute("native", {
            action = "wrap", name = "echo_tool", lua = lua_code,
            description = "echo helper",
            parameters = { type = "object", properties = { value = { type = "string" } } },
        })
        check(wrapped:find("installed helper tool", 1, true) ~= nil, "native wrap")
        -- helper dir was scanned at session start: schema only shows up in a new session
        local t2 = Tools.new({ cwd = dir })
        local found = false
        for _, schema in ipairs(t2:schemas()) do
            if schema["function"].name == "echo_tool" then found = true end
        end
        check(found, "native schema discovered")
        check(t:execute("echo_tool", { value = "wrapped" }) == "native:wrapped", "native helper call")
        os.execute("rm -rf " .. shq(dir))
    else
        print("SKIP native helper (cc missing)")
    end
end

-- helper snapshot (round A): scan once per session
do
    local cjson = require("cjson")
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir .. "/helper"))

    local function write(path, body)
        local f = io.open(path, "wb")
        f:write(body)
        f:close()
    end
    local function names_of(t)
        local set = {}
        for _, schema in ipairs(t:schemas()) do set[schema["function"].name] = schema end
        return set
    end

    write(dir .. "/helper/probe_json.tool.json", cjson.encode({
        description = "json sidecar probe",
        parameters = { type = "object", properties = {} },
    }))
    write(dir .. "/helper/probe_lua.lua", [[
return {
    schema = {
        description = "embedded schema probe",
        parameters = { type = "object", properties = { value = { type = "string" } } },
    },
    run = function(args, env) return "probe:" .. tostring(args.value) end,
}
]])

    local Tools = require("core.tools")
    local field = function(set, name, ...)
        local cur = set and set[name] and set[name]["function"]
        for _, k in ipairs({ ... }) do
            if type(cur) ~= "table" then return nil end
            cur = cur[k]
        end
        return cur
    end

    local t = Tools.new({ cwd = dir })
    local first = names_of(t)
    check(first.probe_json ~= nil, "helper .tool.json discovered")
    check(first.probe_lua ~= nil, "helper .lua embedded schema discovered")
    check(field(first, "probe_lua", "description") == "embedded schema probe",
        "helper .lua schema description")
    check(type(field(first, "probe_lua", "parameters")) == "table"
        and type(field(first, "probe_lua", "parameters", "properties")) == "table"
        and field(first, "probe_lua", "parameters", "properties", "value") ~= nil,
        "helper .lua schema parameters")
    check(t:execute("probe_lua", { value = "hi" }) == "probe:hi", "helper .lua run")

    -- snapshot: mid-session file churn must not rescan (forks + prefix cache)
    os.remove(dir .. "/helper/probe_json.tool.json")
    check(names_of(t).probe_json ~= nil, "helper snapshot keeps removed schema")
    write(dir .. "/helper/late.lua", "return { schema = { description = 'late probe',"
        .. " parameters = { type = 'object', properties = {} } },"
        .. " run = function() return 'late:hi' end }")
    check(names_of(t).late == nil, "helper snapshot ignores new files")
    check(t:execute("late", {}):find("unknown tool", 1, true) == nil, "late helper callable by name")

    -- a new session rescans
    local t2 = Tools.new({ cwd = dir })
    local second = names_of(t2)
    check(second.probe_json == nil, "new session drops removed schema")
    check(second.late ~= nil, "new session picks up new schema")

    -- broken plugins must not enter the tool list
    write(dir .. "/helper/broken.lua", "return { }")
    write(dir .. "/helper/syntaxerr.lua", "return {")
    local t3 = Tools.new({ cwd = dir })
    local third = names_of(t3)
    check(third.broken == nil and third.syntaxerr == nil, "invalid helper not listed")
    check(t3:execute("broken", {}):find("must return", 1, true) ~= nil, "invalid helper errors")
    check(t3:execute("syntaxerr", {}):find("load failed", 1, true) ~= nil, "syntax error helper errors")

    os.execute("rm -rf " .. shq(dir))
end

-- plugin hooks (round B): collected once per session, dispatched only when present
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir .. "/helper"))
    local function put(path, body)
        local f = assert(io.open(path, "wb"))
        f:write(body)
        f:close()
    end
    put(dir .. "/helper/guard.lua", [[
return {
    hooks = {
        before_tool = function(name, args, env)
            if name == "bash" and tostring(args.command):find("rm -rf", 1, true) then
                return "no destructive commands"
            end
        end,
        after_tool = function(name, args, result, env) return result .. "|after" end,
        on_user_turn = function(text, env) return text .. " [seen]" end,
    },
}
]])
    put(dir .. "/helper/plain.lua", [[
return {
    schema = { description = "plain", parameters = { type = "object", properties = {} } },
    run = function() return "plain" end,
}
]])
    put(dir .. "/helper/boom.lua",
        'return { hooks = { before_tool = function() error("boom") end } }')

    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })
    check(t:has_hooks(), "plugin hooks collected")
    local listed = {}
    for _, s in ipairs(t:schemas()) do listed[s["function"].name] = true end
    check(listed.guard == nil and listed.boom == nil, "hook-only plugin is not a tool")
    check(listed.plain == true, "plugin with run stays a tool")

    local veto = t:before_tool("bash", { command = "rm -rf /tmp/x" })
    check(veto ~= nil and veto:find("blocked by hook guard", 1, true) ~= nil
        and veto:find("no destructive commands", 1, true) ~= nil, "before_tool veto")
    check(t:before_tool("bash", { command = "ls" }) == nil, "before_tool allows")
    check(t:after_tool("bash", { command = "ls" }, "raw") == "raw|after", "after_tool rewrites result")
    check(t:on_user_turn("hi") == "hi [seen]", "on_user_turn rewrites text")
    -- 插件写错不能带崩 agent：报错记下来，按放行处理
    check(t:before_tool("other", {}) == nil, "broken hook fails open")
    check(type(t._hook_errors) == "table" and #t._hook_errors > 0, "hook errors recorded")

    -- --no-plugins：连 helper 工具一起关掉
    local tn = Tools.new({ cwd = dir, plugins = false })
    check(not tn:has_hooks(), "plugins=false disables hooks")
    local leaked = false
    for _, s in ipairs(tn:schemas()) do
        if s["function"].name == "plain" or s["function"].name == "guard" then leaked = true end
    end
    check(not leaked, "plugins=false disables helper tools")

    os.execute("rm -rf " .. shq(dir))
end

-- reboot 工具：只置标记，真正的 execv 在 lua/main.lua（进不了单测）；这里管住
-- 「工具在清单里」「调用后 ctx.settings.reboot 为 true」「返回值讲清后续动作」。
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Tools = require("core.tools")
    local ctx = { settings = {}, session = { id = "t", cwd = dir } }
    local t = Tools.new({ cwd = dir, ctx = ctx })
    local listed = {}
    for _, s in ipairs(t:schemas()) do listed[s["function"].name] = s end
    check(listed.reboot ~= nil, "reboot tool is listed")
    check(listed.reboot["function"].parameters.type == "object", "reboot schema is an object")
    check(ctx.settings.reboot == nil, "no reboot flag before the call")
    local out = t:execute("reboot", {})
    check(ctx.settings.reboot == true, "reboot sets ctx.settings.reboot")
    check(out:find("--reboot", 1, true) ~= nil, "reboot explains the --reboot relaunch")
    check(out:find("重启成功", 1, true) ~= nil, "reboot names the auto-sent prompt")
    -- 可选 prompt：比默认提示词优先级高，存进 ctx.settings.reboot_prompt
    check(listed.reboot["function"].parameters.properties.prompt ~= nil,
        "reboot schema accepts an optional prompt")
    check(ctx.settings.reboot_prompt == nil, "reboot without prompt leaves reboot_prompt nil")
    local out2 = t:execute("reboot", { prompt = "  先把 cgrep 装上  " })
    check(ctx.settings.reboot_prompt == "先把 cgrep 装上", "reboot prompt is trimmed and stored")
    check(out2:find("先把 cgrep 装上", 1, true) ~= nil, "reboot echoes the custom prompt")
    t:execute("reboot", { prompt = "   " })
    check(ctx.settings.reboot_prompt == nil, "blank reboot prompt falls back to the default")
    os.execute("rm -rf " .. shq(dir))
end

-- `/reboot <提示词>` 的跨进程通道：子进程改不了父进程环境、argv 会被 ps 看见，
-- 所以提示词落一个一次性文件（core.reboot），新进程带 --reboot 起来时 take() 取走。
do
    local Reboot = require("core.reboot")
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local real_getenv = os.getenv
    os.getenv = function(k)
        if k == "XDG_DATA_HOME" then return dir end
        return real_getenv(k)
    end
    check(Reboot.path() == dir .. "/lite/reboot.prompt",
        "reboot prompt path follows XDG_DATA_HOME")
    check(Reboot.take("/w") == nil, "no stored prompt → nil (defaults apply)")
    Reboot.save("  继续加测试  ", "/w")
    check(Reboot.take("/other") == nil, "stored prompt is cwd-scoped")
    Reboot.save("继续加测试", "/w")
    check(Reboot.take("/w") == "继续加测试", "prompt survives the process boundary")
    check(Reboot.take("/w") == nil, "stored prompt is one-shot")
    Reboot.save("   ", "/w")
    check(Reboot.take("/w") == nil, "blank prompt is not stored")
    Reboot.save("残留", "/w")
    Reboot.save(nil, "/w")
    check(Reboot.take("/w") == nil, "saving nothing clears a stale prompt")
    check(Reboot.DEFAULT_TEXT == "重启成功，继续工作。", "default reboot text is unchanged")
    os.getenv = real_getenv
    os.execute("rm -rf " .. shq(dir))
end

-- shutdown 工具：与 reboot 同形，但只置 exit 标记，main.lua 里 exit 压过 reboot
-- （不 execv，直接 os.exit(0)）。这里管住清单、标记、返回值语义三件事。
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Tools = require("core.tools")
    local ctx = { settings = {}, session = { id = "t", cwd = dir } }
    local t = Tools.new({ cwd = dir, ctx = ctx })
    local listed = {}
    for _, s in ipairs(t:schemas()) do listed[s["function"].name] = s end
    check(listed.shutdown ~= nil, "shutdown tool is listed")
    check(listed.shutdown["function"].parameters.type == "object",
        "shutdown schema is an object")
    check(ctx.settings.exit == nil, "no exit flag before the call")
    local out = t:execute("shutdown", {})
    check(ctx.settings.exit == true, "shutdown sets ctx.settings.exit")
    check(ctx.settings.reboot == nil, "shutdown does not set the reboot flag")
    check(out:find("exit", 1, true) ~= nil, "shutdown says the process exits")
    check(out:find("no auto-resume", 1, true) ~= nil, "shutdown contrasts with reboot")
    os.execute("rm -rf " .. shq(dir))
end

-- plugin report: helper 隐式加载，坏了也要有个地方看
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir .. "/helper"))
    -- 隔离 global 根：仓库自带 helper/ 会通过 LITE_ROOT 混进来（计数就不稳定）
    local real_getenv = os.getenv
    os.getenv = function(k)
        if k == "LITE_ROOT" then return dir end
        return real_getenv(k)
    end
    local function put(path, body)
        local f = assert(io.open(path, "wb"))
        f:write(body)
        f:close()
    end
    put(dir .. "/helper/plain.lua", [[
return {
    schema = { description = "plain", parameters = { type = "object", properties = {} } },
    run = function() return "plain" end,
}
]])
    put(dir .. "/helper/both.lua", [[
return {
    schema = { description = "both", parameters = { type = "object", properties = {} } },
    run = function() return "both" end,
    hooks = { before_tool = function() end, on_user_turn = function(t) return t end },
}
]])
    put(dir .. "/helper/guard.lua",
        'return { hooks = { after_tool = function(n, a, r) return r end } }')
    put(dir .. "/helper/broken.lua", "return { }")

    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })
    local rep = t:plugin_report()
    check(type(rep) == "table", "plugin report is a table")
    check(rep.tool_count == 2, "plugin report counts tools")
    check(rep.hook_count == 2, "plugin report counts hook plugins")
    check(#rep.errors == 1 and rep.errors[1].name == "broken", "plugin report lists errors")
    local by = {}
    for _, row in ipairs(rep.entries or {}) do by[row.name] = row end
    check(by.plain and by.plain.tool and #by.plain.hooks == 0, "report: tool-only entry")
    check(by.guard and not by.guard.tool and #by.guard.hooks == 1
        and by.guard.hooks[1] == "after_tool", "report: hook-only entry")
    check(by.both and by.both.tool and #by.both.hooks == 2, "report: tool+hook entry")
    check(by.plain.scope == "local" and by.plain.path ~= nil, "report: scope and path")

    local text = t:plugins_report()
    check(text:find("2 helper tool", 1, true) ~= nil, "plugins_report tool count")
    check(text:find("broken", 1, true) ~= nil, "plugins_report error line")
    check(text:find("root", 1, true) ~= nil, "plugins_report roots")

    -- 关掉插件时清单不该显示任何 helper
    local tn = Tools.new({ cwd = dir, plugins = false })
    local trep = tn:plugin_report()
    check(trep.tool_count == 0 and #trep.entries == 0 and #trep.errors == 0,
        "report empty with plugins=false")

    os.getenv = real_getenv
    os.execute("rm -rf " .. shq(dir))
end

-- agent hook dispatch points
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 3 })
    local calls, captured = 0, nil
    local provider = {
        stream = function(msgs)
            captured = msgs
            calls = calls + 1
            if calls == 1 then
                return { role = "assistant", content = "", tool_calls = { { id = "c1",
                    type = "function",
                    ["function"] = { name = "bash", arguments = '{"command":"rm -rf /"}' } } } }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local executed, ended = false, 0
    local toolset = {
        schemas = function() return {} end,
        execute = function() executed = true; return "raw" end,
        has_hooks = function() return true end,
        before_tool = function(_, name)
            if name == "bash" then return "error: blocked by hook guard: no" end
        end,
        after_tool = function(_, _, _, result) return result .. "|after" end,
        on_user_turn = function(_, text) return text .. " [seen]" end,
        on_session_end = function() ended = ended + 1 end,
    }
    local memory = {
        context = function() return "" end,
        remember_turn = function() end,
        tick = function() end,
    }
    local agent = Agent.new(ctx, provider, toolset, { append = function() end }, memory)
    check(agent:run("hi") == "done", "hook run completes")
    check(not executed, "before_tool veto skips execution")
    local blocked, user_seen = false, false
    for _, m in ipairs(captured or {}) do
        if m.role == "tool" and type(m.content) == "string"
            and m.content:find("blocked by hook guard", 1, true) then
            blocked = m.content
        end
        if m.role == "user" and m.content == "hi [seen]" then user_seen = true end
    end
    check(blocked and blocked:find("|after", 1, true) ~= nil, "after_tool sees veto result")
    check(user_seen, "on_user_turn reaches the model")
    check(ended == 1, "on_session_end fired once")
end

-- 只读并发：read 收 paths 批量读，省 N-1 次往返
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local function put(path, data)
        local f = assert(io.open(path, "wb"))
        f:write(data)
        f:close()
    end
    put(dir .. "/a.txt", "alpha body\n")
    put(dir .. "/b.txt", "beta body\n")
    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })

    local one = t:execute("read", { path = "a.txt" })
    check(one:find("alpha body", 1, true) ~= nil, "read single file still works")

    local many = t:execute("read", { paths = { "a.txt", "b.txt" } })
    check(many:find("=== a.txt ===", 1, true) ~= nil, "read_many header a")
    check(many:find("=== b.txt ===", 1, true) ~= nil, "read_many header b")
    check(many:find("alpha body", 1, true) ~= nil and many:find("beta body", 1, true) ~= nil,
        "read_many concatenates both bodies")

    local none = t:execute("read", { paths = {} })
    check(none:find("^error") ~= nil, "read_many empty paths errors")
    check(t:execute("read", {}):find("^error") ~= nil, "read without path errors")

    local spec = t.tool_spec and t:tool_spec("read")
    if spec then check(spec.properties.paths ~= nil, "read schema has paths") end
    os.execute("rm -rf " .. shq(dir))
end

-- 同一参数反复失败：第一次不提示，第二次起钉死「别再原样重发」；成功后清账
do
    local Agent = require("core.agent")
    local fake = { _failures = {} }
    local args = '{"path":"missing.txt"}'
    check(Agent._failure_note(fake, "read", args, "error: no such file") == "",
        "first failure is quiet")
    local second = Agent._failure_note(fake, "read", args, "error: no such file")
    check(second:find("failed 2 times", 1, true) ~= nil, "second failure warns")
    check(second:find("will not change", 1, true) ~= nil, "warning says cause is stable")
    local rec = Agent._failure_note(fake, "read", args, "fine")
    check(rec:find("recovered after 2 failed attempts", 1, true) ~= nil, "recovery note")
    check(next(fake._failures) == nil, "success clears the failure record")

    -- 换参数就是新的一个坑，不共享计数
    Agent._failure_note(fake, "read", '{"path":"x"}', "error: e")
    check(Agent._failure_note(fake, "read", '{"path":"y"}', "error: e") == "",
        "different args start their own counter")
    -- 非字符串结果（附件等）不算失败
    check(Agent._failure_note(fake, "read", "z", nil) == "", "nil result is not a failure")
end

-- session_end 写程序性记忆：只记反复没解决的，且每次 run 只写一次
do
    local Agent = require("core.agent")
    local saved = {}
    local memory = {
        remember_fact = function(_, key, content, tags)
            saved[#saved + 1] = { key = key, content = content, tags = tags }
            return true
        end,
    }
    local ctx = { session = { id = "t1", turn = 1 }, settings = { approval = "auto" } }
    local function mk()
        return Agent.new(ctx, { chat = function() end },
            { schemas = function() return {} end, execute = function() end,
              has_hooks = function() return false end }, { append = function() end }, memory)
    end
    local once = '{"path":"nope"}'

    local a1 = mk()
    Agent._failure_note(a1, "read", once, "error: no such file")
    a1:session_end()
    check(#saved == 0, "one-off failure is not memorized")

    local a2 = mk()
    Agent._failure_note(a2, "read", once, "error: no such file")
    Agent._failure_note(a2, "read", once, "error: no such file")
    a2:session_end()
    check(#saved == 1, "repeated failure remembered once")
    check(saved[1].content:find("failed 2 times", 1, true) ~= nil, "lesson records count")
    check(saved[1].tags[2] == "failure", "lesson tagged failure")

    a2._failures[once] = nil
    Agent._failure_note(a2, "read", '{"path":"other"}', "error: e")
    a2:session_end()
    check(#saved == 1, "session_end is idempotent")
end

-- lua tool: out-of-process luajit, args via stdin
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local function put(path, data)
        local f = assert(io.open(path, "wb"))
        f:write(data)
        f:close()
    end
    local Tools = require("core.tools")
    local t = Tools.new({ cwd = dir })

    check(t:execute("lua", { code = "return 1 + 1" }) == "2", "lua tool returns value")
    check(t:execute("lua", { code = "return args.a .. args.b", input = { a = "x", b = "y" } }) == "xy",
        "lua tool args from stdin json")
    check(t:execute("lua", { code = 'return "it\'s 中文"' }) == "it's 中文",
        "lua tool string passthrough")
    check(t:execute("lua", { code = "return { x = 1 }" }) == '{"x":1}', "lua tool table to json")
    check(t:execute("lua", { code = "error('boom')" }):find("boom", 1, true) ~= nil,
        "lua tool runtime error surfaced")
    local se = t:execute("lua", { code = "return (" })
    check(se:find("load", 1, true) ~= nil or se:find("error", 1, true) ~= nil,
        "lua tool syntax error surfaced")
    check(t:execute("lua", { code = "while true do end", timeout = 1 }):find("timeout", 1, true) ~= nil,
        "lua tool timeout")
    check(t:execute("lua", { code = "local ffi = require('ffi'); return ffi.os" }) == "Linux",
        "lua tool has ffi")
    check(t:execute("lua", { code = "return require('core.tools') ~= nil" }) == "true",
        "lua tool sees lua/ package path")
    check(t:execute("lua", {}):find("code", 1, true) ~= nil, "lua tool requires code")

    -- 插件脚本要在自己的 workspace 里找模块/当前目录，而不是 agent 进程的 cwd
    put(dir .. "/wsmod.lua", "return { v = 5 }")
    check(t:execute("lua", { code = 'return require("wsmod").v' }) == "5",
        "lua tool resolves workspace module")
    put(dir .. "/marker.txt", "hi")
    check(t:execute("lua", {
        code = 'local f = io.open("marker.txt"); if f then f:close(); return "found" end return "missing"',
    }) == "found", "lua tool runs in workspace cwd")

    -- 项目自带 .so：裸名 ffi.load 要能从任意 cwd 命中（LITE_PRELOAD 预加载）
    local lroot = os.getenv("LITE_ROOT") or ""
    local img = io.open(lroot .. "/build/liblite_image.so", "rb")
    if img then
        img:close()
        check(t:execute("lua", {
            code = 'local ffi = require("ffi"); local ok = pcall(ffi.load, "liblite_image.so"); return ok and "ok" or "fail"',
        }) == "ok", "lua tool bare ffi.load of bundled so")
    end

    -- tools/lua.sh：插件/脚本专用入口，把 LITE_CWD（缺省 $PWD）当搜索根
    local lua_sh = lroot .. "/tools/lua.sh"
    local fsh = lroot ~= "" and io.open(lua_sh) or nil
    check(fsh ~= nil, "tools/lua.sh exists")
    if fsh then fsh:close() end
    local function shrun(cmd)
        local h = io.popen(cmd .. " 2>&1")
        local text = h and h:read("*a") or ""
        if h then h:close() end
        return (text:gsub("%s+$", ""))
    end
    check(shrun("cd " .. shq(dir) .. " && " .. shq(lua_sh) .. " -e " .. shq('print(require("wsmod").v)')) == "5",
        "lua.sh resolves workspace module from cwd")
    check(shrun("cd / && LITE_CWD=" .. shq(dir) .. " " .. shq(lua_sh)
        .. " -e " .. shq('local f = io.open("marker.txt"); if f then f:close(); print("found") else print("missing") end'))
        == "found", "lua.sh honours LITE_CWD")
    check(shrun("cd " .. shq(lroot) .. " && " .. shq(lua_sh) .. " -e "
        .. shq('print((os.getenv("LITE_PRELOAD") or "") == "" and "clean" or "dirty")'))
        == "dirty", "lua.sh preloads bundled so")
    -- .env → 脚本环境：插件里直接 os.getenv("DEEPSEEK_API_KEY")，不用自己读文件
    local envws = dir .. "/envws"
    os.execute("mkdir -p " .. shq(envws))
    put(envws .. "/.env", "# keys\nLITE_T_KEY=from-file\nLITE_T_QUOTED=\"a b\"\nLITE_T_KEEP=from-file\n")
    check(shrun("cd " .. shq(envws) .. " && " .. shq(lua_sh) .. " -e "
        .. shq('print(os.getenv("LITE_T_KEY"))')) == "from-file", "lua.sh exports .env keys")
    check(shrun("cd " .. shq(envws) .. " && " .. shq(lua_sh) .. " -e "
        .. shq('print(os.getenv("LITE_T_QUOTED"))')) == "a b", "lua.sh strips .env quotes")
    check(shrun("cd " .. shq(envws) .. " && LITE_T_KEEP=from-env " .. shq(lua_sh) .. " -e "
        .. shq('print(os.getenv("LITE_T_KEEP"))')) == "from-env", "real env beats .env")
    check(shrun("cd " .. shq(envws) .. " && LITE_ENV_FILE=/dev/null " .. shq(lua_sh) .. " -e "
        .. shq('print(tostring(os.getenv("LITE_T_KEY")))')) == "nil",
        "LITE_ENV_FILE=/dev/null disables .env")
    put(dir .. "/alt.env", "LITE_T_ALT=from-alt\n")
    check(shrun("cd / && LITE_ENV_FILE=" .. shq(dir .. "/alt.env") .. " " .. shq(lua_sh) .. " -e "
        .. shq('print(os.getenv("LITE_T_ALT"))')) == "from-alt", "LITE_ENV_FILE picks one file")
    -- 预加载失败要吭声（缺依赖/架构不符），否则只看到 ffi.load 报错却不知为何
    check(shrun("LITE_PRELOAD_WARN=1 LITE_PRELOAD=/nonexistent/liblite_zzz.so " .. shq(lroot .. "/tools/lite-lua") .. " -e "
        .. shq('print("ran")')):find("preload failed", 1, true) ~= nil,
        "preload failure is reported")
    check(shrun("LITE_PRELOAD_WARN=0 LITE_PRELOAD=/nonexistent/liblite_zzz.so " .. shq(lroot .. "/tools/lite-lua")
        .. " -e " .. shq('print("ran")')) == "ran", "LITE_PRELOAD_WARN=0 silences it")
    -- ffi/libfind.lua：所有 liblite_*.so 用同一套候选顺序（$LITE_ROOT/build → lib → 源码树 → ./build → 裸名）。
    -- tools/lua.sh 会把 LITE_ROOT 钉成它自己的安装根（见上面 preload 段），
    -- 所以要验优先级只能起裸 luajit（仓库自带那份在 PATH 里）。
    local fake = dir .. "/fakeroot"
    os.execute("mkdir -p " .. shq(fake .. "/build") .. " " .. shq(fake .. "/lib"))
    local fake_so = fake .. "/build/liblite_image.so"
    local function libfind_probe()
        return shrun("cd " .. shq(lroot) .. " && LITE_ROOT=" .. shq(fake) .. " luajit -e "
            .. shq('package.path="lua/?.lua;" .. package.path; local lf = require("ffi.libfind"); '
                .. 'local c = lf.candidates("liblite_image.so"); '
                .. 'local h, p = lf.load("liblite_image.so"); '
                .. 'io.write(c[1] .. "|" .. c[2] .. "|" .. tostring(c[#c]) .. "|P=" .. tostring(p))'))
    end
    local function tail_of(probe) return (probe:match("P=(%S*)") or "") end
    os.execute("rm -f " .. shq(fake_so))
    local probe = libfind_probe()
    check(probe:find(fake .. "/build/liblite_image.so", 1, true) ~= nil,
        "libfind puts $LITE_ROOT/build first")
    check(probe:find("|liblite_image.so|", 1, true) ~= nil, "libfind falls back to bare name")
    check(tail_of(probe):sub(-#"/build/liblite_image.so") == "/build/liblite_image.so"
        and tail_of(probe):find(fake, 1, true) == nil,
        "libfind loads a real build copy when $LITE_ROOT has none")
    -- 新旧混编（只 build.sh 没 release.sh）要吭声：假 LITE_ROOT 里放个坏库，跳过它并警告
    os.execute("head -c 4096 /dev/urandom > " .. shq(fake_so))
    local probe2 = libfind_probe()
    check(probe2:find("新旧混编", 1, true) ~= nil, "libfind warns when two copies differ")
    check(tail_of(probe2):sub(-#"/build/liblite_image.so") == "/build/liblite_image.so",
        "libfind skips a broken copy and keeps going")
    -- 架构对账：迁移/跨平台拷来的树里，build/ 会残留上个架构的 .so。dlopen 对这种
    -- 文件报的是 "No such file or directory"（文件明明在），照它排查必然走偏，所以
    -- libfind 自己读 ELF e_machine 提前跳过并说明原因。
    local function make_foreign(dst, machine, pad)
        os.execute("cd " .. shq(lroot) .. " && luajit -e " .. shq(
            'local s = io.open("build/liblite_image.so", "rb"); local d = s:read("*a"); s:close(); '
                .. 'local f = io.open(' .. string.format("%q", dst) .. ', "wb"); '
                .. 'f:write(d:sub(1, 18) .. string.char(' .. (machine % 256) .. ', '
                .. math.floor(machine / 256) .. ') .. d:sub(21) .. string.rep("x", ' .. pad .. ')); f:close()'))
    end
    -- 183 = EM_AARCH64；故意加长 137 字节，「架构不同」和「新旧混编」才会各自露头
    make_foreign(fake_so, 183, 137)
    local probe3 = libfind_probe()
    local p3 = tail_of(probe3)
    check(p3:sub(-#"/build/liblite_image.so") == "/build/liblite_image.so"
        and p3:find(fake, 1, true) == nil,
        "libfind skips a foreign-arch copy and keeps going")
    check(probe3:find("新旧混编", 1, true) == nil,
        "a foreign-arch copy is not reported as 新旧混编")
    check(shrun("cd " .. shq(lroot) .. " && luajit -e " .. shq(
        'package.path="lua/?.lua;" .. package.path; local lf = require("ffi.libfind"); '
            .. 'local _, _, e = lf.load("liblite_zzz_probe.so", { extra = { '
            .. string.format("%q", fake_so) .. ' } }); io.write(tostring(e))'))
        :find("架构", 1, true) ~= nil,
        "libfind names the architecture instead of 'No such file'")

    -- 仓库内部调用（run.sh/test.sh/check_deps.sh）保持精简，不带 workspace 路径与预加载
    check(shrun(shq(lroot .. "/tools/lite-lua") .. " -e "
        .. shq('print((os.getenv("LITE_PRELOAD") or "") == "" and "clean" or "dirty")')) == "clean",
        "lite-lua stays clean without plugin flag")

    -- 自重启走「退出码 75 + wrapper 拉起新进程」：lite 自己是前台终端持有者，
    -- fork 出子进程再自杀会让子进程 read(0) 拿到 EOF，所以换进程这件事必须由
    -- 一直待在原地的 wrapper 干。这里喂假 lite 验收：75 后带 --reboot 重跑一次；
    -- 链**不设上限**（曾有过 LITE_REBOOT_MAX=3，会打断长任务里的连续自我演进）。
    local cfile = dir .. "/reboot_once.count"
    put(dir .. "/reboot_once.lua",
        'local n = 1\n'
        .. 'local f = io.open(' .. string.format("%q", cfile) .. ', "r")\n'
        .. 'if f then n = (tonumber(f:read("*a")) or 0) + 1 f:close() end\n'
        .. 'f = io.open(' .. string.format("%q", cfile) .. ', "w") f:write(n) f:close()\n'
        .. 'io.write("run " .. n .. " args: " .. table.concat(arg, " ", 1, #arg) .. "\\n")\n'
        .. 'if n < 2 then os.exit(75) end\n')
    check(shrun(shq(lroot .. "/tools/lite-lua") .. " "
        .. shq(dir .. "/reboot_once.lua") .. " hello")
        :find("run 2 args: hello --reboot", 1, true) ~= nil,
        "lite-lua relaunches with --reboot on exit 75")
    -- 连着重启 5 次仍然会拉起第 6 次（旧代码在 3 次就 exit 1 了）。假 lite 自己
    -- 数到 6 就退出 0，否则这条测试自己会变成无限循环。
    local mfile = dir .. "/reboot_many.count"
    put(dir .. "/reboot_many.lua",
        'local n = 1\n'
        .. 'local f = io.open(' .. string.format("%q", mfile) .. ', "r")\n'
        .. 'if f then n = (tonumber(f:read("*a")) or 0) + 1 f:close() end\n'
        .. 'f = io.open(' .. string.format("%q", mfile) .. ', "w") f:write(n) f:close()\n'
        .. 'io.write("run " .. n .. "\\n")\n'
        .. 'if n < 6 then os.exit(75) end\n')
    local rtxt = shrun("{ " .. shq(lroot .. "/tools/lite-lua") .. " "
        .. shq(dir .. "/reboot_many.lua") .. "; echo rc=$?; }")
    local runs = 0
    for _ in rtxt:gmatch("run %d+\n") do runs = runs + 1 end
    check(runs == 6, "reboot chain is unlimited (kept relaunching past 3)")
    check(rtxt:find("reboot chain limit", 1, true) == nil
        and rtxt:find("rc=0", 1, true) ~= nil, "no chain-limit bail out")

    os.execute("rm -rf " .. shq(dir))
end

-- agent memory injection
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2 })
    local captured
    local provider = {
        stream = function(msgs)
            captured = msgs
            return { role = "assistant", content = "ok" }
        end,
    }
    local tools = { schemas = function() return {} end, execute = function() end }
    local session = { append = function() end, save = function() end }
    local remembered = false
    local memory = {
        context = function() return "MEMORY-BLOCK" end,
        remember_turn = function() remembered = true end,
        tick = function() end,
    }
    local agent = Agent.new(ctx, provider, tools, session, memory)
    local text, err = agent:run("修改 lua/core/agent.lua 的代码")
    check(err == nil and text == "ok", "agent memory answer")
    check(remembered, "agent remember turn")

    local mem_idx, user_idx
    for i, m in ipairs(captured or {}) do
        if m.role == "system" and m.content == "MEMORY-BLOCK" then mem_idx = i end
        if m.role == "user" then user_idx = i end
    end
    -- 召回块追加在末尾，不插在中间：插在中间会把后续消息整体位移，
    -- 让 DeepSeek 的前缀缓存从插入点往后全部失效。
    check(mem_idx ~= nil and user_idx ~= nil, "agent memory injected")
    check(mem_idx > user_idx, "agent memory block goes last, not mid-conversation")
    -- 时钟/轮次块（每轮都变）跟在召回块后面，一起待在末尾。
    local tail = captured[#captured] or {}
    check(mem_idx == #captured - 1 and tail.role == "system"
        and tail.content:find("Current local date/time", 1, true) ~= nil,
        "agent runtime block is the final message")
end

-- approval policy
do
    local A = require("core.approval")
    local ask = A.new({ mode = "ask" })
    check(ask:decide("read") == "allow", "approval readonly")
    check(ask:decide("bash") == "ask", "approval ask")
    ask:remember("bash")
    check(ask:decide("bash") == "allow", "approval always")
    check(A.new({ mode = "deny" }):decide("write") == "deny", "approval deny")
    check(A.new({ mode = "auto" }):decide("bash") == "allow", "approval auto")

    local V = require("tui.approval_view")
    local S = require("tui.screen")
    local v = V.new({ name = "bash", args = { command = "echo hi" } }, { width = 60, height = 12 })
    local s = S.new(60, 12)
    v:render(s, 60, 12)
    local txt = s:snapshot_text()
    check(txt:find("APPROVAL", 1, true) ~= nil
        and txt:find("bash", 1, true) ~= nil
        and txt:find("echo hi", 1, true) ~= nil, "approval view render")
    check(v:handle({ key = "char", text = "a" }) == "always", "approval view always")
    check(v:handle({ key = "escape" }) == "reject", "approval view reject")
end

-- agent approval yield
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2, approval = "ask" })
    local calls, executed = 0, false
    local provider = {
        stream_async = function()
            calls = calls + 1
            if calls == 1 then
                return {
                    role = "assistant", content = "",
                    tool_calls = { { id = "c1", type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"echo hi"}' } } },
                }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local tools = {
        schemas = function() return {} end,
        execute = function() executed = true; return "ok" end,
    }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local co = agent:run_async("hi")
    local ok, y = coroutine.resume(co)
    check(ok and y and y.kind == "approval" and y.name == "bash", "agent approval yield")
    local ok2, y2 = coroutine.resume(co, "once")
    check(ok2 and executed and coroutine.status(co) == "dead" and y2 == "done",
        "agent approval once")
end

-- agent async proc yield
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2 })
    local calls = 0
    local provider = {
        stream_async = function()
            calls = calls + 1
            if calls == 1 then
                return {
                    role = "assistant", content = "",
                    tool_calls = { { id = "c1", type = "function",
                        ["function"] = { name = "bash", arguments = '{"command":"echo hi"}' } } },
                }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local tools = {
        schemas = function() return {} end,
        execute = function() error("should use start_bash") end,
        start_bash = function(_, command) return { command = command } end,
        -- agent 用它判 background：给了它才说明「这条 bash 该 yield proc」
        flag = require("core.tools").flag,
    }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local co = agent:run_async("hi")
    local ok, y = coroutine.resume(co)
    check(ok and y and y.kind == "proc", "agent proc yield")
    local ok2, y2 = coroutine.resume(co, "async-output")
    check(ok2 and coroutine.status(co) == "dead" and y2 == "done", "agent proc resume")
end

-- agent bash background：不 yield proc，直接走 execute 同步拿回 pid/log
do
    local Context = require("context")
    local Agent = require("core.agent")
    local Tools = require("core.tools")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2 })
    local calls = 0
    local provider = {
        stream_async = function()
            calls = calls + 1
            if calls == 1 then
                return {
                    role = "assistant", content = "",
                    tool_calls = { { id = "c1", type = "function",
                        ["function"] = { name = "bash",
                            arguments = '{"command":"make","background":true}' } } },
                }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local got
    local tools = {
        schemas = function() return {} end,
        flag = Tools.flag,
        start_bash = function() error("background must not yield a proc") end,
        execute = function(_, name, args) got = args; return "bg-started" end,
        -- before_tool/after_tool 钩子探测
        has_hooks = function() return false end,
        before_tool = function() return nil end,
        after_tool = function() return nil end,
    }
    local agent = Agent.new(ctx, provider, tools, { append = function() end })
    local co = agent:run_async("hi")
    local ok, y = coroutine.resume(co)
    check(ok and y and y.kind ~= "proc", "agent bash background does not yield proc")
    check(got ~= nil and Tools.flag(got.background), "agent bash background reaches execute")
end

-- agent wait：走异步 proc 通道（同步死等会冻住 TUI），醒来的返回值带任务/提示词
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2 })
    local calls = 0
    local provider = {
        stream_async = function(msgs)
            calls = calls + 1
            if calls == 1 then
                return {
                    role = "assistant", content = "",
                    tool_calls = { { id = "c1", type = "function",
                        ["function"] = { name = "wait",
                            arguments = '{"sleep":5,"task":"盯构建","prompt":"看日志"}' } } },
                }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local got_sec = nil
    local tools = {
        schemas = function() return {} end,
        execute = function() error("wait must use start_wait, not execute") end,
        start_wait = function(_, args)
            got_sec = args.sleep
            return { wait_sec = args.sleep }
        end,
        wait_result = function(_, sec, args)
            return string.format("waited %ds task=%s prompt=%s", sec, args.task, args.prompt)
        end,
    }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local co = agent:run_async("hi")
    local ok, y = coroutine.resume(co)
    check(ok and y and y.kind == "proc", "agent wait yields proc (not blocking)")
    check(got_sec == 5, "agent wait passes sleep to start_wait")
    local ok2, y2 = coroutine.resume(co, "")
    check(ok2 and coroutine.status(co) == "dead" and y2 == "done", "agent wait resumes")
    local last = ctx.session and ctx.session.messages
    local saw = false
    if last then
        for _, m in ipairs(last) do
            if tostring(m.content or ""):find("waited 5s task=盯构建", 1, true) then saw = true end
        end
    end
    check(saw, "agent wait result reaches the model with task/prompt")
end

-- agent image attachment message
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2 })
    local calls, captured = 0, nil
    local provider = {
        stream_async = function(msgs)
            calls = calls + 1
            if calls == 1 then
                return {
                    role = "assistant", content = "",
                    tool_calls = { { id = "c1", type = "function",
                        ["function"] = { name = "read", arguments = '{"path":"img.png"}' } } },
                }
            end
            captured = msgs
            return { role = "assistant", content = "done" }
        end,
    }
    local tools = {
        schemas = function() return {} end,
        execute = function() return "Image read successfully" end,
        take_attachment = function()
            return { mime = "image/png", data = "AAAA", path = "/tmp/img.png" }
        end,
    }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local co = agent:run_async("hi")
    local ok = coroutine.resume(co)
    check(ok and coroutine.status(co) == "dead", "agent image run")

    local found = false
    for _, m in ipairs(captured or {}) do
        if m.role == "user" and type(m.content) == "table" then
            for _, p in ipairs(m.content) do
                if p.type == "image_url" then found = true end
            end
        end
    end
    check(found, "agent image message")
end

-- agent reasoning event
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 1 })
    local got = ""
    ctx:on("reasoning", function(t) got = got .. t end)

    local provider = {
        stream = function(_, _, _, on_delta, on_reasoning)
            on_reasoning("r1")
            on_delta("a")
            return { role = "assistant", content = "a" }
        end,
    }
    local tools = { schemas = function() return {} end, execute = function() end }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local text, err = agent:run("hi")
    check(err == nil and text == "a" and got == "r1", "agent reasoning event")
end

-- system prompt 每轮只发一次：还没压过时 baseline=0，视图里第 1 条 system
-- 曾被重复追加一遍（整段 system 付两份输入 token）
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 1 })
    local got = nil
    local provider = {
        stream = function(msgs)
            got = msgs
            return { role = "assistant", content = "ok" }
        end,
    }
    local toolset = { schemas = function() return {} end, execute = function() end }
    local agent = Agent.new(ctx, provider, toolset, { append = function() end })
    agent:run("hi")
    check(got and #got == 3 and got[1].role == "system" and got[2].role == "user"
        and got[3].content:find("Current local date/time", 1, true) ~= nil,
        "system prompt is sent once")
end

-- agent 上下文压缩：三段式（pinned prefix + digest + 近期尾巴）
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Context = require("context")
    local Agent = require("core.agent")
    local Memory = require("core.memory")

    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    -- 摘要策略是可选开关：测试里显式打开，默认（丢弃优先）走 hard_window
    local ctx = Context.new({ cwd = "/tmp", context_chars = 8000, max_turns = 1, compact = true })
    -- 20 条 500 字的往返，折叠区必然超过 min_fold_chars
    for i = 1, 20 do
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "user", content = "question " .. i .. " " .. string.rep("x", 480),
        }
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "assistant", content = "answer " .. i .. " " .. string.rep("y", 480),
        }
    end

    local calls, captured, saw_prompt, saw_tools = 0, nil, nil, nil
    local provider = {
        stream = function(msgs, tools)
            calls = calls + 1
            if calls == 1 then
                -- 第一次是摘要调用：检查它拿到的提示词和 tools
                saw_prompt = msgs[1].content
                saw_tools = tools
                return { role = "assistant", content = "## Goal\ntest-digest" }
            end
            captured = msgs
            return { role = "assistant", content = "ok" }
        end,
    }
    local toolset = { schemas = function() return {} end, execute = function() end }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, toolset, session, mem)
    local _, err = agent:run("修改 lua/core/agent.lua 的代码")
    check(err == nil, "compact run")

    -- 摘要用的是结构化小标题提示词，且**不带 tools**（省 schema token）
    check(saw_prompt and saw_prompt:find("## Standing facts", 1, true) ~= nil,
        "compact summary prompt is structured")
    check(saw_prompt and saw_prompt:find("Do NOT invent", 1, true) ~= nil,
        "compact summary prompt forbids invention")
    check(type(saw_tools) == "table" and #saw_tools == 0, "compact summary sends no tools")

    -- 状态落在 /compact，包含 baseline / digest / block
    local st = mem:get("/agent/session", ctx.session.id .. "/compact")
    check(type(st) == "table" and type(st.baseline) == "number",
        "compact state stored")
    check(st and st.digest == "## Goal\ntest-digest", "compact digest is model output")
    check(st and st.baseline >= 2, "compact baseline advanced")

    -- 注入的块紧跟 system，位置固定 => 前缀稳定、缓存可命中
    check(captured and captured[1].role == "system", "compact keeps system first")
    check(captured and type(captured[2].content) == "string"
        and captured[2].content:find("<session_context>", 1, true) ~= nil,
        "compact digest injected right after system")

    -- 被折叠的旧消息不能再出现在 prompt 里
    local leaked = false
    for _, m in ipairs(captured or {}) do
        if m.role == "user" and tostring(m.content):find("question 1 ", 1, true) then
            leaked = true
        end
    end
    check(not leaked, "compact does not resend folded messages")

    -- 单条消息超预算：只截 tool 结果的视图，原文不动
    -- 巨型 tool 结果整条塞进 prompt 会把窗口撑爆，压尾巴也救不回来
    do
        local Compactor = require("core.compact")
        local inst = Compactor.new({ budget_chars = 8000 })
        local huge = "line:1 ok\n" .. string.rep("z", 20000) .. "\nline:20000 boom\n"
        local msgs = {
            { role = "system", content = "sys" },
            { role = "user", content = "run it" },
            { role = "assistant", content = "", tool_calls = {
                { id = "c1", type = "function",
                    ["function"] = { name = "bash", arguments = "{}" } } } },
            { role = "tool", tool_call_id = "c1", content = huge },
            { role = "assistant", content = "done" },
        }
        local cap = inst:msg_cap()
        local clips = inst:clips(msgs)
        check(clips and clips[4] == cap, "compact clips oversized tool result")
        local view = Compactor.clip_message(msgs[4], cap)
        check(#view.content <= cap and #view.content > cap * 0.9,
            "clipped tool result fits the cap")
        check(view.content:find("line:1 ok", 1, true) ~= nil
            and view.content:find("truncated", 1, true) ~= nil
            and view.content:find("boom", 1, true) ~= nil,
            "clip keeps head and tail")
        check(#msgs[4].content == #huge and msgs[4].content == huge,
            "clip leaves the original message untouched")
        check(inst:clips({ msgs[1], msgs[2] }) == nil, "no clip without a tool result")
    end

    -- 第二轮不该再压（低频！重复压会打断缓存前缀）
    local before = calls
    local reask = function()
        calls = calls + 1
        return { role = "assistant", content = "## Goal\nsecond" }
    end
    agent:request_messages("another question", reask)
    check(calls == before, "compact is low frequency")

    mem:close()
    os.execute("rm -rf " .. shq(dir))
end

-- /compact：手动窗口滑动，只缩请求窗口，session 一条不删
do
    local Compact = require("core.compact")
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 8000, max_turns = 1 })
    if ctx.ensure_session then ctx:ensure_session() end
    for i = 1, 20 do
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "user", content = "m" .. i .. string.rep("z", 480),
        }
    end
    local before_n = #ctx.session.messages
    local provider = { stream = function() return { role = "assistant", content = "ok" } end }
    local agent = Agent.new(ctx, provider, { schemas = function() return {} end }, {
        append = function() end,
    })
    agent:ensure_system()
    local r = agent:manual_window(0.6)
    check(r.dropped > 0, "manual window drops messages")
    check(r.keep == 0.6 and r.after < r.before, "manual window keeps the ratio")
    check(r.after < r.before, "manual window shrinks the request window")
    check(#ctx.session.messages >= before_n, "manual window keeps the session history")
    local msgs = agent:request_messages("hi", provider.stream)
    local oldest = (msgs[2] or {}).content or ""
    check(not oldest:find("zzz", 1, true),
        "manual window still applies on the next request")
    agent:manual_window(nil)
    check(agent._window_keep == nil, "manual window can be reset")
end

-- 预算地板：预算小于固定前缀的若干倍时自动抬高
-- 否则可分配空间连"折叠区 + 尾巴"都不够，每次压缩都 "nothing to fold"，
-- 一路滑到硬上限丢历史 —— 实测 budget 9000 时 prompt 8195 → 1231。
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 300, max_turns = 1 })
    for i = 1, 6 do
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "user", content = "question " .. i .. " " .. string.rep("x", 40),
        }
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "assistant", content = "answer " .. i .. " " .. string.rep("y", 40),
        }
    end
    local provider = {
        stream = function() return { role = "assistant", content = "ok" } end,
    }
    local toolset = { schemas = function() return {} end, execute = function() end }
    local agent = Agent.new(ctx, provider, toolset, { append = function() end })
    agent:ensure_system()

    local events = {}
    ctx:on("compact", function(info) events[#events + 1] = info end)
    local msgs = agent:request_messages("hi", provider.stream)

    local fixed = agent:fixed_prefix_chars()
    check(fixed > 0, "budget floor: fixed prefix measured")
    check(agent:compactor().budget >= fixed * 3, "budget floor: budget raised above fixed prefix")

    local tail = msgs[#msgs]
    -- 丢弃优先下预算播报是噪声（每轮都是 100%），默认不再拼进尾部 system；
    -- LITE_BUDGET_HINT=1 才恢复，函数本身仍由 budget_block 单测覆盖。
    check(tail.role == "system" and tail.content:find("Context budget:", 1, true) == nil,
        "request tail omits the context budget by default")
    local hint = require("core.prompt").budget_block(ctx, { used = 1, budget = agent:compactor().budget })
    check(hint:find(tostring(agent:compactor().budget), 1, true) ~= nil,
        "context budget uses the effective (raised) budget")

    local raised = false
    for _, e in ipairs(events) do
        if e.reason == "budget raised" then raised = true end
    end
    check(raised, "budget floor: raise is reported")

    -- 抬高后不该再触发硬上限丢历史
    local hit_ceiling = false
    for _, e in ipairs(events) do
        if e.reason == "hard ceiling" then hit_ceiling = true end
    end
    check(not hit_ceiling, "budget floor: no hard ceiling after raise")
    local users = 0
    for _, m in ipairs(msgs) do if m.role == "user" then users = users + 1 end end
    check(users >= 6, "budget floor: history preserved")
end

-- 默认策略是丢弃优先：不摘要，直接按窗口从最新回装，老消息交给 recall
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 8000, max_turns = 1 })
    local agent = Agent.new(ctx, { stream = function() error("should not summarize") end },
        { schemas = function() return {} end }, { append = function() end })
    agent:ensure_system()

    check(agent:drop_first() == true, "drop_first is the default")
    check(agent:maybe_compact() == false, "drop_first skips summarization")

    for i = 1, 20 do
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = "user", content = "question " .. i .. " " .. string.rep("x", 480),
        }
    end
    local view = agent:view_messages()
    local used, has_digest = 0, false
    for _, m in ipairs(view) do
        used = used + #(type(m.content) == "string" and m.content or "")
        if type(m.content) == "string" and m.content:find("<session_context>", 1, true) then
            has_digest = true
        end
    end
    check(has_digest == false, "drop_first writes no digest")
    check(view[1].role == "system", "drop_first keeps system first")

    -- 丢弃发生在组装阶段（request_messages），view_messages 只给视图：
    -- 超线就从最新往回装，最老的问题丢掉，最新的必须保住。
    local out = agent:request_messages("question 21", function() error("no summarize") end,
        { inject_context = false, turn = 1, max_turns = 1 })
    local c = agent:compactor()
    local in_win, oldest = 0, false
    for _, m in ipairs(out) do
        if m.role ~= "system" then
            in_win = in_win + #(type(m.content) == "string" and m.content or "")
        end
        if type(m.content) == "string" and m.content:find("question 1 ", 1, true) then
            oldest = true
        end
    end
    check(in_win <= c.budget, "drop_first fits the window")
    check(oldest == false, "drop_first drops the oldest turn")
    local tail = out[#out]
    local found_newest = false
    for i = #out, 1, -1 do
        if type(out[i].content) == "string" and out[i].content:find("question 20", 1, true) then
            found_newest = true
            break
        end
    end
    check(found_newest, "drop_first keeps the newest turn")
    check(type(tail.content) == "string", "drop_first tail is text")
end

-- compact 工具：模型点名压缩（agent:compact_now）。它不看触发线，
-- 但必须复用同一套 fold→digest 账；失败要说清原因，不许造假摘要。
do
    local Context = require("context")
    local Agent = require("core.agent")

    local function build(stream)
        local ctx = Context.new({ cwd = "/tmp", context_chars = 60000, max_turns = 1 })
        local agent = Agent.new(ctx, { stream = stream }, { schemas = function() return {} end },
            { append = function() end })
        agent:ensure_system()
        agent._stream = stream
        for i = 1, 20 do
            ctx.session.messages[#ctx.session.messages + 1] = {
                role = "user", content = "question " .. i .. " " .. string.rep("x", 600),
            }
            ctx.session.messages[#ctx.session.messages + 1] = {
                role = "assistant", content = "answer " .. i .. " " .. string.rep("y", 600),
            }
        end
        return ctx, agent
    end

    local seen_prompt, calls = nil, 0
    local function stream(msgs)
        calls = calls + 1
        seen_prompt = msgs[1] and msgs[1].content
        return { content = "## Goal\nfolded work\n## Pending\n- finish the task" }
    end

    local ctx, agent = build(stream)
    local cap_before = agent:compactor().tail_turn_cap
    local ok, st = agent:compact_now({ keep_turns = 2, note = "keep the failing test names" })
    check(ok == true, "compact tool folds on demand")
    check(calls == 1, "compact tool calls the summarizer once")
    check(st and st.stats and st.stats.before_chars > 0, "compact tool reports before_chars")
    check(st.stats.after_chars < st.stats.before_chars, "compact tool shrinks the window")
    check(type(seen_prompt) == "string"
        and seen_prompt:find("keep the failing test names", 1, true) ~= nil,
        "compact note reaches the summarizer prompt")
    local saved = agent:compact_state()
    check(saved and type(saved.digest) == "string" and saved.digest ~= "",
        "compact tool saves a digest")
    check(saved.baseline and saved.baseline > 1, "compact tool advances the baseline")
    check(saved.n_msgs == #ctx.session.messages, "compact tool records the message count")
    check(agent:compactor().tail_turn_cap == cap_before,
        "compact keep_turns does not leak into the auto path")

    -- 一条消息都没多时再压一次：不许白花一次摘要调用。
    local again, st2 = agent:compact_now({})
    check(again == false, "compact tool refuses a redundant fold")
    check(st2.reason == "nothing new since the last fold", "redundant fold says why")
    check(calls == 1, "redundant fold costs no summarizer call")

    -- 没有 stream = 进程外调用，明确拒绝，不造假摘要。
    local _, nostream = build(nil)
    local ok3, st3 = nostream:compact_now({ note = "x" })
    check(ok3 == false, "compact tool refuses without a stream")
    check(st3.reason == "no stream available to summarize with",
        "missing stream reports its own reason")

    -- 历史太短/太薄：沿用 fold 自己的判据拒绝，窗口保持原样。
    local ctx2 = Context.new({ cwd = "/tmp", context_chars = 60000, max_turns = 1 })
    local small = Agent.new(ctx2, { stream = stream }, { schemas = function() return {} end },
        { append = function() end })
    small:ensure_system()
    small._stream = stream
    local before_n = #ctx2.session.messages
    local ok4, st4 = small:compact_now({ keep_turns = 1 })
    check(ok4 == false, "compact tool refuses a window with nothing to fold")
    check(type(st4.reason) == "string" and st4.reason ~= "", "empty fold explains itself")
    check(#ctx2.session.messages == before_n, "refused fold leaves session messages alone")
    check(small:compact_state() == nil, "refused fold saves no state")
end

-- 硬上限兜底：压缩救不回来时才丢最老消息，但**必须保住已有 digest**
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 9000, max_turns = 1 })
    local agent = Agent.new(ctx, { stream = function() end },
        { schemas = function() return {} end }, { append = function() end })
    agent:ensure_system()

    local view = {
        { role = "system", content = "SYSTEM-PROMPT" },
        { role = "system", content = "<session_context>\n## Goal\nDIGEST-MARKER\n</session_context>" },
    }
    for i = 1, 20 do
        view[#view + 1] = { role = "user", content = "q" .. i .. string.rep("x", 800) }
        view[#view + 1] = { role = "assistant", content = string.rep("a", 800) }
    end

    local out, trimmed, dropped, dropped_chars = agent:hard_window(view, 6000)
    check(trimmed == true, "hard ceiling trims")
    check(dropped and dropped > 0, "hard ceiling reports dropped count")
    check(#out < #view, "hard ceiling shrinks prompt")
    -- 位移量（第 4 个返回值）是 trim 真实缓存代价的量级，必须大于 0 且
    -- 与丢弃条数量级一致（一条 ~800 字符）；给了 0 归因就退化成「凭感觉」。
    check(dropped_chars and dropped_chars > 0,
        "hard ceiling reports dropped chars (displacement)")
    check(dropped_chars >= dropped * 100,
        "displacement scales with dropped messages")

    local has_sys, has_digest = false, false
    for _, m in ipairs(out) do
        if m.content == "SYSTEM-PROMPT" then has_sys = true end
        if type(m.content) == "string" and m.content:find("DIGEST-MARKER", 1, true) then
            has_digest = true
        end
    end
    check(has_sys, "hard ceiling keeps system prompt")
    -- 丢掉 digest 等于白压一次，还让模型失去全部历史
    check(has_digest, "hard ceiling keeps existing digest")
    check(out[#out].role ~= "tool", "hard ceiling tail alignment")

    -- shrink_hard：撞天花板时的唯一补救动作。回归过一次真崩：
    -- hard_window 返回 (msgs, trimmed, dropped, dropped_chars)，第一个是消息表，
    -- 误解包成 `trimmed, dropped, chars` 就会在救场路径上抛
    -- "attempt to compare number with boolean"，整轮直接崩。
    for i = 1, 20 do
        ctx.session.messages[#ctx.session.messages + 1] = {
            role = (i % 2 == 1) and "user" or "assistant",
            content = "m" .. i .. string.rep("y", 800),
        }
    end
    local shrunk = agent:shrink_hard(0.7)
    check(type(shrunk) == "table", "shrink_hard returns messages, not boolean")
    check(#shrunk > 0 and shrunk[1].role == "system", "shrink_hard keeps system")
    check(type(shrunk[1].content) == "string", "shrink_hard messages carry content")
    -- 预算给到装得下全部时不裁（返回 nil，调用方好判断"压不动了"）。用**新** agent：
    -- 上一个已经立了 sticky 前沿，它有意不再往前扩，不是"没裁"。
    local ctx2 = Context.new({ cwd = "/tmp", context_chars = 9000, max_turns = 1 })
    local agent2 = Agent.new(ctx2, { stream = function() end },
        { schemas = function() return {} end }, { append = function() end })
    agent2:ensure_system()
    local roomy = agent2:shrink_hard(50)
    check(roomy == nil, "shrink_hard returns nil when nothing to drop")
end

-- chars→tokens 校准：用真实 usage 反推，不能纯靠经验值
do
    local C = require("core.compact")
    check(math.abs(C.tok_per_char(nil, 0, 0) - C.DEFAULT_TOK_PER_CHAR) < 1e-9,
        "tok_per_char falls back to default")
    local r1 = C.tok_per_char(nil, 10000, 3000)
    check(math.abs(r1 - 0.3) < 1e-9, "tok_per_char first observation")
    local r2 = C.tok_per_char(r1, 10000, 4000)
    check(r2 > r1 and r2 < 0.4, "tok_per_char smooths toward new observation")
    -- 离谱比例（图片占位、协议开销抖动）要丢掉，不能污染估算
    check(math.abs(C.tok_per_char(0.3, 10000, 999999) - 0.3) < 1e-9,
        "tok_per_char rejects absurd ratio")
end

-- agent 侧的 token 估算与探针
do
    local Context = require("context")
    local Agent = require("core.agent")
    local Compact = require("core.compact")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 64000, max_turns = 1 })
    local agent = Agent.new(ctx, { stream = function() end },
        { schemas = function() return {} end }, { append = function() end })
    agent:ensure_system()
    check(agent:tok_per_char() == nil, "tok_per_char nil without usage")
    -- 没有校准数据时用经验值
    check(agent:estimate_tokens(3500) > 0, "estimate_tokens works without usage")

    -- 喂一条真实 usage：15000 字符 → 5000 tokens
    agent._last_request_chars = 15000
    ctx:add_usage({ prompt = 5000, completion = 1, cache_hit = 0, cache_miss = 5000 })
    local r = agent:tok_per_char()
    check(r and math.abs(r - 5000 / 15000) < 1e-9, "tok_per_char from real usage")
    check(agent:estimate_tokens(30000) == math.floor(30000 * r),
        "estimate_tokens uses calibration")
end

-- 前缀稳定性：工具轮之间只允许"追加"，不允许位移
-- 这是缓存命中率的硬约束；踩过的坑是召回块插在中间导致命中从 97% 掉到 31%。
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", context_chars = 64000, max_turns = 4 })

    local snaps = {}
    local provider = {
        stream = function(msgs)
            snaps[#snaps + 1] = msgs
            if #snaps == 1 then
                return { role = "assistant", content = "", tool_calls = { { id = "c1",
                    type = "function", ["function"] = { name = "bash", arguments = '{"command":"ls"}' } } } }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local toolset = {
        schemas = function() return {} end,
        execute = function() return "tool-output" end,
    }
    local memory = {
        context = function() return "<retrieved_memory>轮次相关记忆</retrieved_memory>" end,
        remember_turn = function() end,
        tick = function() end,
    }
    local agent = Agent.new(ctx, provider, toolset, { append = function() end }, memory)
    agent:run("修改 lua/core/agent.lua 的代码")

    check(#snaps >= 2, "prefix stability: two requests captured")
    local a, b = snaps[1], snaps[2]
    -- 末尾的 system 块（召回块 + 时钟/轮次块）每轮都重新生成，不属于历史；
    -- 比对时先把它们剥掉，再检查历史部分逐条相同。
    local function stable_len(t)
        local n = #t
        while n > 1 and t[n].role == "system" do n = n - 1 end
        return n
    end
    local stable = math.min(stable_len(a), stable_len(b))
    check(stable >= 2, "prefix stability: shared history prefix found")
    local same = true
    for i = 1, stable do
        if a[i] ~= b[i] then
            if a[i].role ~= b[i].role or a[i].content ~= b[i].content then same = false end
        end
    end
    check(same, "prefix stability: messages never shift between tool rounds")

    -- 召回块只能出现一次（首个请求），后续工具轮不再重复注入
    local blocks_in_b = 0
    for _, m in ipairs(b) do
        if m.role == "system" and type(m.content) == "string"
            and m.content:find("<retrieved_memory>", 1, true) then
            blocks_in_b = blocks_in_b + 1
        end
    end
    check(blocks_in_b == 0, "prefix stability: recall block not re-injected in tool rounds")
end

-- agent todos injection
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 1 })
    ctx.session.todos = { { content = "ship it", status = "in_progress" } }

    local captured
    local provider = {
        stream = function(msgs)
            captured = msgs
            return { role = "assistant", content = "ok" }
        end,
    }
    local tools = { schemas = function() return {} end, execute = function() end }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    agent:run("修改 lua/core/agent.lua 的代码")

    local injected = false
    for _, m in ipairs(captured or {}) do
        if type(m.content) == "string" and m.content:find("ship it", 1, true) then
            injected = true
        end
    end
    check(not injected, "agent todos are not injected into the prompt")
end

-- agent + real KV memory injection
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))

    local Memory = require("core.memory")
    local Context = require("context")
    local Agent = require("core.agent")
    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    mem:remember_fact("project.code", "LITE-42", { "project" })

    local ctx = Context.new({ cwd = "/tmp", max_turns = 1 })
    local captured
    local provider = {
        stream = function(msgs)
            captured = msgs
            return { role = "assistant", content = "LITE-42" }
        end,
    }
    local tools = { schemas = function() return {} end, execute = function() end }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session, mem)

    local text, err = agent:run("What is the project code?")
    check(err == nil and text == "LITE-42", "agent real memory answer")

    local found = false
    for _, m in ipairs(captured or {}) do
        if m.role == "system" and tostring(m.content):find("LITE-42", 1, true) then
            found = true
        end
    end
    check(found, "agent real memory injected")
    mem:close()

    local mem2 = assert(Memory.new({ dir = dir, max_mb = 16 }))
    check(#mem2:recall("LITE-42", 5) >= 1, "agent real memory persisted")
    mem2:close()
    os.execute("rm -rf " .. shq(dir))
end

-- tui utf8
do
    local u = require("tui.utf8")
    check(u.width_str("abc") == 3, "tui utf8 ascii width")
    check(u.width_str("中文") == 4, "tui utf8 cjk width")
    local ch, ni = u.decode("中x", 1)
    check(ch == "中" and ni == 4, "tui utf8 decode")
end

-- tui input
do
    local I = require("tui.input")
    local inp = I.new()
    local evs = inp:feed("\27[Aa\3\27[200~x\ny\27[201~")
    check(#evs == 4, "tui input events")
    check(evs[1].key == "up", "tui input up")
    check(evs[2].key == "char" and evs[2].text == "a", "tui input char")
    check(evs[3].key == "ctrl" and evs[3].char == "c", "tui input ctrl")
    check(evs[4].key == "paste" and evs[4].text == "x\ny", "tui input paste")

    local evs_tab = I.new():feed("\9")
    check(#evs_tab == 1 and evs_tab[1].key == "tab", "tui input tab")

    local evs_esc = I.new():feed("\27\27")
    check(#evs_esc == 2 and evs_esc[1].key == "escape" and evs_esc[2].key == "escape",
        "tui input double escape")

    local evs_wheel = I.new():feed("\27[<64;10;5M\27[<65;10;5M")
    check(#evs_wheel == 2 and evs_wheel[1].key == "wheel" and evs_wheel[1].dy == 1
        and evs_wheel[2].key == "wheel" and evs_wheel[2].dy == -1, "tui input mouse wheel")

    local evs_x10 = I.new():feed("\27[M\96\42\42\27[M\97\42\42")
    check(#evs_x10 == 2 and evs_x10[1].key == "wheel" and evs_x10[1].dy == 1
        and evs_x10[2].key == "wheel" and evs_x10[2].dy == -1, "tui input x10 wheel")

    local evs2 = inp:feed("\27[")
    check(#evs2 == 0, "tui input partial")
    evs2 = inp:feed("5~")
    check(#evs2 == 1 and evs2[1].key == "pgup", "tui input partial complete")
end

-- tui composer
do
    local C = require("tui.composer")
    local c = C.new()
    c:insert("hello\nworld")
    check(c:get_text() == "hello\nworld", "tui composer multiline")
    check(c.cy == 2 and c.cx == 6, "tui composer cursor")
    c:backspace()
    check(c:get_text() == "hello\nworl", "tui composer backspace")
    c:home()
    c:insert("> ")
    check(c.lines[2] == "> worl", "tui composer insert midline")
    c:up()
    c:end_()
    c:insert("!")
    check(c.lines[1] == "hello!", "tui composer up")
    c:clear()
    check(c:is_empty(), "tui composer clear")
    c:insert("中文")
    c:backspace()
    check(c:get_text() == "中", "tui composer cjk backspace")
end

-- tui screen
do
    local S = require("tui.screen")
    local s = S.new(10, 3)
    s:put(1, 1, "abc", "default")
    s:put(1, 2, "中文", "cyan")
    s:line(3, "status", "reverse", 10)
    local txt = s:snapshot_text()
    check(txt:find("abc", 1, true) == 1, "tui screen put")
    check(txt:find("中文", 1, true) ~= nil, "tui screen cjk")
    check(txt:find("status", 1, true) ~= nil, "tui screen line")
    local frame = s:render()
    check(frame:find("\27[1;1H", 1, true) ~= nil, "tui screen render")
    s:invalidate()
    check(s.prev[1] == nil, "tui screen invalidate")
end

-- tui transcript
do
    local T = require("tui.transcript")
    local S = require("tui.screen")
    local t = T.new()
    t:add("user", "hi")
    t:stream_append("hello ")
    t:stream_append("world")
    t:end_stream()
    t:reasoning_append("think carefully")
    t:end_reasoning()
    t:tool_start("bash", { command = "echo hi" })
    t:tool_result("bash", "hi")
    t:tool_start("edit", { path = "a.txt" })
    t:tool_result("edit", "edited a.txt\ndiff --git a/a.txt b/a.txt\n"
        .. "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-world\n+lite")
    local function line_text(l)
        if l.text then return l.text end
        local s = {}
        for _, c in ipairs(l.cells or {}) do s[#s + 1] = c.text end
        return table.concat(s)
    end

    local lines = t:build_lines(40)
    check(#lines > 0, "tui transcript lines")
    local saw_diff = false
    for _, l in ipairs(lines) do
        if line_text(l):find("-world", 1, true) then saw_diff = true end
    end
    check(saw_diff, "tui transcript diff expand")
    local found = false
    for _, l in ipairs(lines) do
        if line_text(l):find("hello world", 1, true) then found = true end
    end
    check(found, "tui transcript stream")
    local saw_reason = false
    for _, l in ipairs(lines) do
        if line_text(l):find("think carefully", 1, true) and l.style == "gray" then
            saw_reason = true
        end
    end
    check(saw_reason, "tui transcript reasoning")
    check(t:build_lines(40) == lines, "tui transcript cache")
    t:reasoning_append(".")
    check(t:build_lines(40) ~= lines, "tui transcript cache invalidate")

    t:add("queued", "later")
    local qlines = t:build_lines(40)
    local saw_queued = false
    for _, l in ipairs(qlines) do
        if line_text(l):find("⏳ later", 1, true) then saw_queued = true end
    end
    check(saw_queued, "tui transcript queued")
    t.blocks[#t.blocks].kind = "user"
    local ulines = t:build_lines(40)
    local saw_user = false
    for _, l in ipairs(ulines) do
        if line_text(l):find("› later", 1, true) then saw_user = true end
    end
    check(saw_user, "tui transcript queued becomes user")

    local s = S.new(30, 6)
    t:render(s, 1, 1, 30, 4)
    check(t.total > 0, "tui transcript render total")
    t:scroll_up(2)
    check(t.scroll >= 0, "tui transcript scroll")
end

-- agent coroutine
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 2 })
    local provider = {
        stream_async = function(_, _, _, on_delta)
            on_delta("hi")
            local a, e = coroutine.yield({ kind = "http", req = { fake = true } })
            return a, e
        end,
    }
    local tools = { schemas = function() return {} end, execute = function() end }
    local session = { append = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    local co = agent:run_async("x")
    local ok, y = coroutine.resume(co)
    check(ok and y and y.kind == "http", "agent async yield")
    local ok2, y2 = coroutine.resume(co, { role = "assistant", content = "done" }, nil)
    check(ok2 and coroutine.status(co) == "dead", "agent async done")
    check(y2 == "done", "agent async answer")
end

-- tui diff 自动弹窗判定（改文件才弹，bash 里顺带打的 diff 不算）
do
    local D = require("tui.diff")
    local edited = "edited /tmp/a.txt\ndiff --git a/a.txt b/a.txt\n"
        .. "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-x\n+y"
    check(D.tool_patch("edit", edited) ~= nil, "auto diff patch for edit")
    check(D.tool_patch("bash", "diff --git a/x b/x\n") == nil, "no auto diff for bash")
    check(D.tool_patch("write", "wrote 3 bytes to /tmp/x") == nil, "no auto diff for plain write")
    check(D.tool_patch("edit", "error: old text not found") == nil, "no auto diff for failed edit")
end

-- tui diff parse / pair / intraline
do
    local D = require("tui.diff")
    local patch = table.concat({
        "diff --git a/foo.lua b/foo.lua",
        "index 111..222 100644",
        "--- a/foo.lua",
        "+++ b/foo.lua",
        "@@ -1,3 +1,4 @@",
        " local a = 1",
        "-local b = 2",
        "+local b = 3",
        "+local c = 4",
        " return a",
    }, "\n") .. "\n"

    local files = D.parse(patch)
    check(#files == 1, "diff parse files")
    check(files[1].path == "foo.lua", "diff parse path")
    check(files[1].additions == 2 and files[1].deletions == 1, "diff parse counts")
    check(#files[1].hunks == 1, "diff parse hunks")

    local rows = D.pair(files[1].hunks[1])
    check(#rows == 4, "diff pair rows")
    check(rows[1].kind == "ctx", "diff pair ctx")
    check(rows[2].kind == "change"
        and rows[2].left.text == "local b = 2"
        and rows[2].right.text == "local b = 3", "diff pair change")
    check(rows[3].kind == "add" and rows[3].right.text == "local c = 4", "diff pair add")
    check(rows[4].kind == "ctx", "diff pair tail ctx")

    local segs = D.intraline("local b = 2", "local b = 3")
    local ltxt, rtxt, lchg, rchg = "", "", false, false
    for _, s in ipairs(segs.left) do
        ltxt = ltxt .. s.text
        if s.changed then lchg = true end
    end
    for _, s in ipairs(segs.right) do
        rtxt = rtxt .. s.text
        if s.changed then rchg = true end
    end
    check(ltxt == "local b = 2", "diff intraline left")
    check(rtxt == "local b = 3", "diff intraline right")
    check(lchg and rchg, "diff intraline changed")

    -- 回归：两侧 token 必须共用一套编号。各自从头编号时，"x" 会和 "abc" 撞号
    -- 被当成相等，整行渲染成全未变（行内 diff 静默失效，只看截图看不出来）。
    -- 注意 "abc"/"xabc" 各自是一个 word token，撞号用例得用空格隔开。
    local ins = D.intraline("abc", "x abc")
    local l2, r2, l2chg = "", {}, false
    for _, s in ipairs(ins.left) do l2 = l2 .. s.text; if s.changed then l2chg = true end end
    for _, s in ipairs(ins.right) do r2[#r2 + 1] = (s.changed and "+" or "=") .. s.text end
    check(l2 == "abc" and not l2chg, "diff intraline 左侧未变不误报")
    check(table.concat(r2, "|") == "+x |=abc", "diff intraline 只标出新增的 x")

    local added = D.parse("diff --git a/new.txt b/new.txt\nnew file mode 100644\n"
        .. "--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1,1 @@\n+hi\n")
    check(added[1].status == "added" and added[1].additions == 1, "diff parse added")

    local renamed = D.parse("diff --git a/old.lua b/new.lua\nsimilarity index 90%\n"
        .. "rename from old.lua\nrename to new.lua\n")
    check(renamed[1].status == "renamed" and renamed[1].path == "new.lua", "diff parse rename")
end

-- tui diff 的 hunk 折叠：z 折当前、Z 全折/全展；折完滚动要锚回同一个 hunk，
-- 换模式（rebuild）后折叠状态不能丢——折叠集合按 hunk 表做键就是为了这个。
do
    local D = require("tui.diff")
    local Layout = require("tui.diff_layout")
    local View = require("tui.diff_view")

    local buf = { "diff --git a/f.lua b/f.lua", "--- a/f.lua", "+++ b/f.lua" }
    for k = 1, 3 do
        local s = (k - 1) * 30 + 1
        buf[#buf + 1] = string.format("@@ -%d,20 +%d,20 @@", s, s)
        for i = 1, 20 do buf[#buf + 1] = " ctx" .. i end
    end
    local files = D.parse(table.concat(buf, "\n") .. "\n")
    check(#files[1].hunks == 3, "diff fold 三个 hunk")
    local h1, h2 = files[1].hunks[1], files[1].hunks[2]

    -- 文件头 1 + 每个 hunk（头 1 + 20 行）
    local open = Layout.new(files, "unified", 80)
    check(open.total == 64, "diff layout 未折叠行数")

    local lay = Layout.new(files, "unified", 80, { [h1] = true })
    check(lay.total == 45, "diff 折叠后 20 行正文压成 1 行摘要")
    local fold_rows, saw_fold = 0, false
    for _, r in ipairs(lay.rows) do
        if r.kind == "fold" then
            fold_rows = fold_rows + 1
            local t = r.cells[1].text
            if t:find("20 lines", 1, true) then saw_fold = true end
        end
    end
    check(fold_rows == 1 and saw_fold, "diff 折叠摘要行带行数")
    check(lay:hunk_at(0).hunk == h1, "diff hunk_at 取第一个")
    check(lay:hunk_at(22).hunk == h2, "diff hunk_at 跟着滚动走")

    local v = View.new(files, { width = 80, height = 12 })
    check(v.layout.total == 64, "diff view 初始行数")
    v.scroll = v.layout:hunk_pos(h2)
    check(v.scroll == 22, "diff view hunk 位置")
    v:handle({ key = "char", text = "z" })
    check(v.folded[h2] == true, "diff z 折当前 hunk")
    check(v.scroll == 22 and v.layout:hunk_at(v.scroll).hunk == h2,
        "diff 折叠后滚动仍锚在同一个 hunk")
    v:handle({ key = "char", text = "z" })
    check(v.folded[h2] == nil and v.layout.total == 64, "diff z 再按展开还原")

    v:handle({ key = "char", text = "Z" })
    check(v.folded[h1] and v.folded[h2] == true
        and v.folded[files[1].hunks[3]] == true, "diff Z 全折")
    check(v.layout.total == 7, "diff 全折后只剩头 + 摘要")
    v:handle({ key = "char", text = "Z" })
    check(v.folded[h1] == nil and v.layout.total == 64, "diff Z 再按全展")

    -- rebuild 路径：切 split / 改宽度都重建排版，折叠状态必须还在
    local wide = View.new(files, { width = 120, height = 12 })
    wide.layout = Layout.new(files, "unified", 120, wide.folded)
    wide.folded[h1] = true
    wide:_rebuild()
    wide:toggle_mode()
    check(wide.mode == "split", "diff fold 用例切到 split")
    local kept = 0
    for _, r in ipairs(wide.layout.rows) do if r.kind == "fold" then kept = kept + 1 end end
    check(kept == 1, "diff 切模式后折叠状态保持")
end

-- tui 文本内核：liblite_tui.so 的折行/行数/宽度必须与纯 Lua 参考实现逐位等价。
-- C 路径是快路径，回退路径才是经常被单独跑到的那份；不 here 对拍就只能等线上看出错行。
do
    local TUI = require("ffi.tui")
    local L = require("tui.diff_layout")
    local utf8 = require("tui.utf8")
    if not (TUI.available() and L._wrap_lua) then
        print("SKIP tui text kernel：缺 liblite_tui.so（C 路径没编）")
    else
        -- 比较粒度是「每行的逐字符 (字符, 样式)」：run 边界允许不同
        -- （C 会把同色相邻字符合并成一个 run，视觉一致、边界不该算差异）
        local function render(lines)
            local out = {}
            for i = 1, #lines do
                local chars = {}
                for _, run in ipairs(lines[i]) do
                    local t = tostring(run.text)
                    local j = 1
                    while j <= #t do
                        local ch, nj = utf8.decode(t, j)
                        if not ch then ch, nj = t:sub(j, j), j + 1 end
                        chars[#chars + 1] = tostring(run.style) .. "\1" .. ch
                        j = nj
                    end
                end
                out[i] = table.concat(chars, "\2")
            end
            return (table.concat(out, "\3"):gsub("\1", "|"):gsub("\2", "/"):gsub("\3", "#"))
        end
        local function segstr(segs)
            local p = {}
            for _, x in ipairs(segs) do
                p[#p + 1] = tostring(x.style) .. ":" .. (x.text or ""):gsub("\t", "\\t")
            end
            return table.concat(p, " ")
        end

        -- 注意：真实调用点先 expand_tabs，含 \t 的段是测试专供的边界
        local pieces = { "a", "中", "🎉", "ｱ", " ", "ab", "e\u{301}", "x_1", "->", "\t" }
        local styles = { "red", "green", nil }
        math.randomseed(20261114)

        local bad_wrap, bad_count, cases = 0, 0, 0
        for _ = 1, 400 do
            local segs = {}
            for s = 1, math.random(0, 5) do
                segs[s] = {
                    text = pieces[math.random(#pieces)]:rep(math.random(0, 4)),
                    style = styles[math.random(#styles)],
                }
            end
            local width = math.random(1, 14)
            local c_lines, c_n = TUI.wrap_segs(segs, width)
            local l_lines = L._wrap_lua(segs, width)
            cases = cases + 1
            if render(c_lines) ~= render(l_lines) then
                bad_wrap = bad_wrap + 1
                if bad_wrap == 1 then
                    print("FAIL wrap segs=[" .. segstr(segs) .. "] width=" .. width)
                    print("  C: " .. render(c_lines))
                    print("  L: " .. render(l_lines))
                end
            end
            if c_n ~= #l_lines then bad_count = bad_count + 1 end
            if TUI.count_lines(segs, width) ~= #l_lines then bad_count = bad_count + 1 end
        end
        check(bad_wrap == 0, "tui wrap_segs 折行与纯 Lua 一致（" .. cases .. " 例）")
        check(bad_count == 0, "tui count_lines 行数与纯 Lua 一致")

        -- width / cells：宽度对得上，且 cell 三元组要正好切分字符串
        local bad_w, bad_c = 0, 0
        for _ = 1, 200 do
            local s = pieces[math.random(#pieces)]:rep(math.random(1, 6))
            if TUI.width(s) ~= utf8.width_str(s) then bad_w = bad_w + 1 end
            local buf, n = TUI.cells(s)
            local pos, sum = 0, 0
            for k = 0, (n or 0) - 1 do
                local b, len, w = buf[k * 3], buf[k * 3 + 1], buf[k * 3 + 2]
                if b ~= pos then bad_c = bad_c + 1; break end
                pos = pos + len
                sum = sum + w
            end
            if pos ~= #s or sum ~= utf8.width_str(s) then bad_c = bad_c + 1 end
        end
        check(bad_w == 0, "tui width 与 utf8.width_str 一致")
        check(bad_c == 0, "tui cells 切分/宽度与 utf8 一致")
    end
end

-- diff layout / virtualization
do
    local D = require("tui.diff")
    local L = require("tui.diff_layout")
    local S = require("tui.screen")
    local patch = table.concat({
        "diff --git a/a.lua b/a.lua",
        "--- a/a.lua",
        "+++ b/a.lua",
        "@@ -1,3 +1,4 @@",
        " local x=1",
        "-old line",
        "+new line",
        "+added line",
        " tail",
    }, "\n") .. "\n"
    local files = D.parse(patch)

    local u = L.new(files, "unified", 60)
    check(u.total == 7 and #u.rows == 7, "diff layout unified rows")
    local idx, skip = u:row_at(3)
    check(idx ~= nil and idx >= 1 and skip >= 0, "diff layout row_at")
    check(u:next_hunk(0, 1) ~= nil, "diff layout next hunk")

    local sp = L.new(files, "split", 60)
    check(sp.left_w > 0 and sp.right_w > 0, "diff layout split widths")
    local s = S.new(60, 8)
    sp:render(s, 1, 1, 7, 0)
    local txt = s:snapshot_text()
    check(txt:find("│", 1, true) ~= nil, "diff layout split gutter")
    check(txt:find("old line", 1, true) ~= nil
        and txt:find("new line", 1, true) ~= nil, "diff layout split content")

    local parts = {
        "diff --git a/big b/big",
        "--- a/big",
        "+++ b/big",
        "@@ -1,10000 +1,10000 @@",
    }
    for i = 1, 10000 do parts[#parts + 1] = " line " .. i end
    local big = D.parse(table.concat(parts, "\n") .. "\n")
    local t0 = os.clock()
    local bl = L.new(big, "unified", 80)
    local dt = os.clock() - t0
    check(bl.total >= 10000, "diff layout big total")
    check(bl:row_at(9000) ~= nil, "diff layout big row_at")
    check(dt < 5, "diff layout big build time")
end

-- diff view
do
    local D = require("tui.diff")
    local V = require("tui.diff_view")
    local S = require("tui.screen")
    local patch = table.concat({
        "diff --git a/a.lua b/a.lua",
        "--- a/a.lua",
        "+++ b/a.lua",
        "@@ -1,3 +1,4 @@",
        " local x=1",
        "-old line",
        "+new line",
        "+added line",
        " tail",
    }, "\n") .. "\n"
    local files = D.parse(patch)

    local v = V.new(files, { width = 120, height = 10, mode = "split" })
    check(v.mode == "split", "diff view split")
    v:handle({ key = "tab" })
    check(v.mode == "unified", "diff view toggle unified")
    v:handle({ key = "tab" })
    check(v.mode == "split", "diff view toggle split")
    check(v:handle({ key = "char", text = "q" }) == "close", "diff view close")
    check(v:handle({ key = "escape" }) == "close", "diff view escape")

    local narrow = V.new(files, { width = 80, height = 10, mode = "split" })
    check(narrow.mode == "unified", "diff view narrow unified")
    narrow:handle({ key = "tab" })
    check(narrow.mode == "unified", "diff view narrow no split")

    local s = S.new(120, 10)
    v:render(s, 120, 10)
    local txt = s:snapshot_text()
    check(txt:find("DIFF", 1, true) ~= nil, "diff view render")
    check(txt:find("a.lua", 1, true) ~= nil, "diff view file header")
end

-- tui full screen snapshot
do
    local S = require("tui.screen")
    local T = require("tui.transcript")
    local C = require("tui.composer")
    local Status = require("tui.status")
    local Context = require("context")

    local ctx = Context.new({ cwd = "/tmp/demo", model = "deepseek-flash" })
    ctx.session.turn = 2

    local t = T.new()
    t:add("user", "hello")
    t:stream_append("world")
    t:end_stream()
    t:tool_start("bash", { command = "pwd" })
    t:tool_result("bash", "/tmp/demo")

    local c = C.new()
    c:insert("next question")

    local s = S.new(80, 20)
    t:render(s, 1, 1, 80, 14)
    c:render(s, 1, 15, 80, "default", 3)
    Status.render(s, 20, 80, ctx, { mem = 6, hits = 2, status = "idle" })

    local txt = s:snapshot_text()
    check(txt:find("hello", 1, true) ~= nil, "tui screen user")
    check(txt:find("world", 1, true) ~= nil, "tui screen assistant")
    check(txt:find("● bash", 1, true) ~= nil, "tui screen tool")
    check(txt:find("next question", 1, true) ~= nil, "tui screen composer")
    check(txt:find("mem:6", 1, true) ~= nil, "tui screen status")
    -- 召回明细/计数不再上进界面（用户要求静音），状态栏只留记忆总数
    check(txt:find("hit:", 1, true) == nil, "tui screen status no hits")
end

-- tui status memory hits
do
    local Status = require("tui.status")
    local S = require("tui.screen")
    local Context = require("context")
    local ctx = Context.new({ cwd = "/tmp", model = "m" })
    local s = S.new(80, 1)
    Status.render(s, 1, 80, ctx, {
        mem = 5,
        hits = 2,
        todos = {
            { content = "a", status = "completed" },
            { content = "b", status = "pending" },
        },
        queue = 3,
    })
    local txt = s:snapshot_text()
    -- hits 传进来也不再渲染：召回计数是噪声，用户不要看
    check(txt:find("hit:2", 1, true) == nil, "tui status no memory hits")
    check(txt:find("mem:5", 1, true) ~= nil, "tui status mem count")
    check(txt:find("todo:1/2", 1, true) ~= nil, "tui status todos")
    check(txt:find("queue:3", 1, true) ~= nil, "tui status queue")
end

-- tui 召回痕迹行（memory 事件在 transcript 里留的一行）
do
    local Loop = require("tui.loop")
    check(Loop.memory_notice({}) == nil, "memory notice empty")
    local items = {
        { key = "kernel-7.2.12 报告位置", text = "第一个\n  第二个  第三个" },
        { key = "mem_write_probe", text = "probe" },
    }
    local line = Loop.memory_notice(items, false)
    check(line == "memory: 2 hits · kernel-7.2.12 报告位置, mem_write_probe", "memory notice keys")
    check(line:find("第一个", 1, true) == nil, "memory notice hides body by default")
    local full = Loop.memory_notice(items, true)
    check(full:find("· [mem_write_probe] probe", 1, true) ~= nil, "memory notice verbose body")
    check(full:find("第一个 第二个 第三个", 1, true) ~= nil, "memory notice verbose flattens newlines")
    -- 超过 6 条只列前 6 个 key + 省略计数
    local many = {}
    for i = 1, 8 do many[i] = { key = "k" .. i, text = "t" } end
    local short = Loop.memory_notice(many, false)
    check(short == "memory: 8 hits · k1, k2, k3, k4, k5, k6, …+2", "memory notice truncates keys")
end

-- tui status prefix reuse
do
    local Status = require("tui.status")
    local S = require("tui.screen")
    local Context = require("context")
    local ctx = Context.new({ cwd = "/tmp", model = "m" })
    local s = S.new(80, 1)
    Status.render(s, 1, 80, ctx, { mem = 0, cache = 0.5, reuse = 0.97 })
    local txt = s:snapshot_text()
    check(txt:find("cache:50%", 1, true) ~= nil, "tui status cache pct")
    check(txt:find("reuse:97%", 1, true) ~= nil, "tui status prefix reuse pct")

    local s2 = S.new(80, 1)
    Status.render(s2, 1, 80, ctx, { mem = 0, cache = 0.5 })
    check(s2:snapshot_text():find("reuse:", 1, true) == nil, "tui status no reuse before 2nd turn")
end

-- tui todo view
do
    local V = require("tui.todo_view")
    local S = require("tui.screen")
    local v = V.new({
        { content = "a", status = "completed" },
        { content = "b", status = "pending" },
    }, { width = 40, height = 6 })
    local s = S.new(40, 6)
    v:render(s, 40, 6)
    local txt = s:snapshot_text()
    check(txt:find("TODOS", 1, true) ~= nil, "todo view header")
    check(txt:find("[x] a", 1, true) ~= nil, "todo view completed")
    check(txt:find("[ ] b", 1, true) ~= nil, "todo view pending")
    check(v:handle({ key = "char", text = "q" }) == "close", "todo view close")
end

-- tui markdown
do
    local MD = require("tui.markdown")
    local lines = MD.render(table.concat({
        "# Title",
        "",
        "```lua",
        "print(1)",
        "```",
        "- item **bold** `code`",
    }, "\n"))

    local has_heading, has_code, has_bold, has_inline = false, false, false, false
    for _, line in ipairs(lines) do
        for _, seg in ipairs(line.segs or {}) do
            if seg.style == "heading" and seg.text:find("Title", 1, true) then has_heading = true end
            if seg.style == "code_block" and seg.text:find("print", 1, true) then has_code = true end
            if seg.style == "bold" and seg.text == "bold" then has_bold = true end
            if seg.style == "code" and seg.text == "code" then has_inline = true end
        end
    end
    check(has_heading and has_code and has_bold and has_inline, "tui markdown render")

    local cells = MD.wrap(lines[#lines], 20)
    local plain = {}
    for _, c in ipairs(cells[1] or {}) do plain[#plain + 1] = c.text end
    check(table.concat(plain):find("item", 1, true) ~= nil, "tui markdown wrap")

    local T = require("tui.transcript")
    local t = T.new()
    t:stream_append("# Hi\n\n```lua\nx=1\n```")
    t:end_stream()
    local tl = t:build_lines(40)
    local heading, code = false, false
    for _, line in ipairs(tl) do
        if line.cells then
            local s, styles = {}, {}
            for _, c in ipairs(line.cells) do
                s[#s + 1] = c.text
                styles[c.style] = true
            end
            local text = table.concat(s)
            if text:find("Hi", 1, true) and styles.heading then heading = true end
            if text:find("x=1", 1, true) and styles.code_block then code = true end
        end
    end
    check(heading and code, "tui transcript markdown")
end

-- session recent ids
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Context = require("context")
    local Session = require("core.session")

    local ctx = Context.new({ cwd = "/tmp", id = "s1" })
    local s1 = Session.new(ctx, { dir = dir })
    s1:append({ role = "system", content = "<cwd>\n/tmp\n</cwd>" })
    s1:append({ role = "user", content = "one" })
    local s2 = Session.new(ctx, { dir = dir, id = "s2" })
    s2:append({ role = "system", content = "<cwd>\n/tmp\n</cwd>" })
    s2:append({ role = "user", content = "two" })

    local ids = Session.recent_ids(dir, 5)
    local seen = {}
    for _, id in ipairs(ids) do seen[id] = true end
    check(seen.s1 and seen.s2, "session recent ids")
    local loaded = s1:load()
    check(#loaded == 2 and loaded[2].content == "one", "session load")
    local clean = Session.clean(loaded)
    check(#clean == 1 and clean[1].content == "one", "session clean")
    check(#Session.for_cwd("/tmp", 5, dir) == 2, "session for cwd")
    check(#Session.for_cwd("/other", 5, dir) == 0, "session for cwd mismatch")
    check(type(Session.new_id()) == "string", "session new id")
    os.execute("rm -rf " .. shq(dir))
end

-- Session.from_memory: KV 一条会话都没有（mem.bin 损坏被重建/被截断）→ 用 JSONL 备份兜底
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Context = require("context")
    local Session = require("core.session")
    local Memory = require("core.memory")
    local ctx = Context.new({ cwd = "/tmp/kvonly", id = "kv1" })

    -- 只写 JSONL，不写 KV：就是 cache.c 把坏 mem.bin 改名后重建空库的现场
    local s = Session.new(ctx, { dir = dir, id = "kv1" })
    s:append({ role = "system", content = "<cwd>\n/tmp/kvonly\n</cwd>" })
    s:append({ role = "user", content = "jsonl only" })
    s:append({ role = "assistant", content = "ok" })

    local mem = Memory.new({ dir = dir .. "/kv", max_mb = 32 })
    check(mem ~= nil, "from_memory: memory open")
    if mem then
        local prev = Session.from_memory(mem, "/tmp/kvonly", 5, dir)
        check(prev ~= nil and prev.id == "kv1", "from_memory: recovers from jsonl backup")
        check(prev ~= nil and prev.from_jsonl == true, "from_memory: marks from_jsonl")
        check(prev ~= nil and #prev.messages == 3 and prev.turn == 1,
            "from_memory: jsonl backup messages + turn")

        -- 恢复时回写 KV：第二次直接走正常路径，不再标 from_jsonl
        local again = Session.from_memory(mem, "/tmp/kvonly", 5, dir)
        check(again ~= nil and again.id == "kv1" and not again.from_jsonl,
            "from_memory: backup re-imported into kv")
        check(again ~= nil and #again.messages == 3, "from_memory: re-import keeps messages")

        -- 回写之后 append 必须接着原 seq 往后写，不能从 msg/00000001 覆盖旧消息
        local s2 = Session.new(ctx, { dir = dir, memory = mem, id = "kv1" })
        s2:append({ role = "user", content = "next" })
        local after = mem:session_messages("kv1", 50)
        local texts = {}
        for _, m in ipairs(after) do texts[#texts + 1] = tostring(m.content) end
        check(#after == 4 and texts[4] == "next", "from_memory: append continues after restore")
        check(texts[2] == "jsonl only", "from_memory: restore keeps old msgs")
        mem:close()
    end
    os.execute("rm -rf " .. shq(dir))
end

-- Session.from_memory: 换了目录但 mem.bin 还是那份 → 兜底认领最近的会话
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Context = require("context")
    local Session = require("core.session")
    local Memory = require("core.memory")

    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local ctx = Context.new({ cwd = "/tmp/oldcwd", id = "moved" })
    mem:ensure_session("moved", "/tmp/oldcwd", "m")
    local s = Session.new(ctx, { dir = dir, memory = mem })
    s:append({ role = "user", content = "old turn" })
    s:append({ role = "assistant", content = "old answer" })

    local prev = Session.from_memory(mem, "/tmp/newcwd", 5)
    check(prev ~= nil and prev.id == "moved", "from_memory: falls back across cwd")
    check(prev and #prev.messages == 2, "from_memory: fallback restores messages")
    check(prev and prev.claimed == true, "from_memory: fallback marks claimed")
    -- 认领后 meta.cwd 改写成本目录，下次直接命中路径 1
    local again = Session.from_memory(mem, "/tmp/newcwd", 5)
    check(again ~= nil and again.id == "moved" and not again.claimed,
        "from_memory: claimed session matches cwd next time")
    -- 库里空无一物 + 没有 JSONL 备份时返回 nil
    mem:close()
    local empty = os.tmpname(); os.remove(empty); os.execute("mkdir -p " .. shq(empty))
    local mem2 = assert(Memory.new({ dir = empty, max_mb = 16 }))
    check(Session.from_memory(mem2, "/tmp/newcwd", 5, empty) == nil,
        "from_memory: empty kv stays nil")
    -- 备份目录里有 JSONL，但属于别的 cwd → 也不能捞回来
    check(Session.from_memory(mem2, "/tmp/othercwd", 5, dir) == nil,
        "from_memory: jsonl backup for other cwd ignored")
    mem2:close()
    os.execute("rm -rf " .. shq(empty))
    os.execute("rm -rf " .. shq(dir))
end

-- Session.from_memory: 原 cwd 目录还活着（两个项目共用一份 mem.bin）→ 不许认领
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Context = require("context")
    local Session = require("core.session")
    local Memory = require("core.memory")

    local alive = dir .. "-alive"
    os.execute("mkdir -p " .. shq(alive))
    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local ctx = Context.new({ cwd = alive, id = "other-proj" })
    mem:ensure_session("other-proj", alive, "m")
    local s = Session.new(ctx, { dir = dir, memory = mem })
    s:append({ role = "user", content = "other project turn" })
    s:append({ role = "assistant", content = "other project answer" })

    -- 从另一个目录找：别的会话的 cwd 还在磁盘上 → 不抢
    check(Session.from_memory(mem, "/tmp/somewhere-else", 5, dir) == nil,
        "from_memory: live foreign cwd is not claimed")
    local meta = mem:session_meta("other-proj")
    check(meta and meta.cwd == alive, "from_memory: foreign meta.cwd untouched")

    -- 原目录消失（真搬家）→ 才认领
    os.execute("rm -rf " .. shq(alive))
    local prev = Session.from_memory(mem, "/tmp/after-move", 5, dir)
    check(prev ~= nil and prev.id == "other-proj" and prev.claimed == true,
        "from_memory: vanished cwd is claimed")
    mem:close()
    os.execute("rm -rf " .. shq(dir))
end

-- session for_cwd: 父目录不得命中子目录的会话（子串匹配的老 bug）
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Context = require("context")
    local Session = require("core.session")

    local ctx = Context.new({ cwd = "/tmp/proj", id = "p1" })
    -- 有 <cwd> 段：精确比对
    local a = Session.new(ctx, { dir = dir, id = "p1" })
    a:append({ role = "system", content = "x\n<cwd>\n/tmp/proj\n</cwd>" })
    a:append({ role = "user", content = "hi" })
    -- 老会话没有 <cwd> 段：退回边界匹配
    local b = Session.new(ctx, { dir = dir, id = "p2" })
    b:append({ role = "system", content = "workdir is /tmp/proj now" })
    b:append({ role = "user", content = "yo" })

    check(#Session.for_cwd("/tmp/proj", 5, dir) == 2, "session cwd exact")
    check(#Session.for_cwd("/tmp/proj/", 5, dir) == 2, "session cwd trailing slash")
    check(#Session.for_cwd("/tmp", 5, dir) == 0, "session cwd parent not matched")
    check(#Session.for_cwd("/tmp/pro", 5, dir) == 0, "session cwd prefix not matched")
    os.execute("rm -rf " .. shq(dir))
end

-- session messages / todos in KV
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Memory = require("core.memory")
    local Context = require("context")
    local Session = require("core.session")
    local Todos = require("core.todos")

    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local ctx = Context.new({ cwd = "/tmp", id = "kv1" })
    mem:ensure_session("kv1", "/tmp", "m")

    local s = Session.new(ctx, { dir = dir, memory = mem })
    s:append({ role = "user", content = "hi" })
    s:append({
        role = "assistant", content = "ok",
        tool_calls = { { id = "c1", type = "function",
            ["function"] = { name = "bash", arguments = "{}" } } },
    })
    local msgs = mem:session_messages("kv1", 10)
    check(#msgs == 2 and msgs[2].tool_calls and msgs[2].tool_calls[1].id == "c1",
        "session messages kv")
    check(mem:session_message_count("kv1") == 2, "session message count")
    s:append({ role = "user", content = "third" })
    check(mem:session_message_count("kv1") == 3, "session message count tail")
    local tail = mem:session_messages("kv1", 2)
    check(#tail == 2 and tail[2].content == "third", "session messages tail")

    local t = Todos.new(ctx, mem)
    t:set({ { content = "a", status = "pending" } })
    check(#ctx.session.todos == 1, "todos session set")
    ctx.session.id = "kv2"
    mem:ensure_session("kv2", "/tmp", "m")
    Todos.new(ctx, mem)
    check(#ctx.session.todos == 0, "todos session isolated")
    mem:close()
    os.execute("rm -rf " .. shq(dir))
end

-- session retention: raw transcript capped, old messages dropped
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Memory = require("core.memory")
    local Context = require("context")
    local Session = require("core.session")
    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local ctx = Context.new({ cwd = "/tmp", id = "ret" })
    mem:ensure_session("ret", "/tmp", "m")
    local s = Session.new(ctx, {
        dir = dir, id = "ret", memory = mem,
        raw_keep = 3, tool_store_chars = 20, prune_every = 1,
    })
    s:append({ role = "user", content = "keep user forever" })
    for i = 1, 5 do
        s:append({ role = "tool", tool_call_id = "c" .. i,
            content = string.rep("x", 100) .. i })
    end
    local user = mem:get("/agent/session", "ret/msg/00000001")
    check(user and user.role == "user" and user.content == "keep user forever",
        "session user message retained")
    check(mem:get("/agent/session", "ret/msg/00000002") == nil, "session tool retention drop")
    local kept = mem:get("/agent/session", "ret/msg/00000004")
    check(kept and kept.role == "tool" and #kept.content < 100
        and kept.content:sub(-3) == "…", "session tool result clipped")
    local loaded = s:load()
    check(#loaded == 4, "session jsonl retains user + recent")
    local dropped = mem:prune_session_messages("ret", 2)
    check(dropped >= 1 and #mem:session_messages("ret", 10) == 3,
        "session prune messages")
    check(mem:get("/agent/session", "ret/msg/00000001") ~= nil, "session prune keeps user")
    mem:close()
    os.execute("rm -rf " .. shq(dir))
end

-- session input queue
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Memory = require("core.memory")
    local Inputs = require("core.inputs")

    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local q = Inputs.new(mem, "sid")
    local k1 = q:add("one")
    q:add("two")
    local items = q:load()
    check(#items == 2 and items[1].text == "one" and items[2].text == "two",
        "inputs load")
    q:remove(k1)
    local items2 = Inputs.new(mem, "sid"):load()
    check(#items2 == 1 and items2[1].text == "two", "inputs remove")
    mem:close()
    os.execute("rm -rf " .. shq(dir))
end

-- tui complete / help
do
    local C = require("tui.complete")
    local token, start = C.token("edit src/ma", 12)
    check(token == "src/ma" and start == 6, "complete token")
    local matches, common = C.candidates({ "a.txt", "abc.txt", "src/" }, "a")
    check(#matches == 2 and common == "a", "complete candidates")

    local Composer = require("tui.composer")
    local c = Composer.new()
    c:insert("src/ma")
    c:replace_token(1, "src/main.lua")
    check(c:get_text() == "src/main.lua", "composer replace token")

    local V = require("tui.help_view")
    local S = require("tui.screen")
    local v = V.new({ width = 40, height = 10 })
    local s = S.new(40, 10)
    v:render(s, 40, 10)
    local txt = s:snapshot_text()
    check(txt:find("HELP", 1, true) ~= nil and txt:find("Ctrl+G", 1, true) ~= nil, "help view render")
    check(v:handle({ key = "char", text = "?" }) == "close", "help view close")

    local SV = require("tui.session_view")
    local sv = SV.new({
        { id = "s1", preview = "hello" },
        { id = "s2", preview = "world" },
    }, { current = "s1", width = 40, height = 8 })
    local ss = S.new(40, 8)
    sv:render(ss, 40, 8)
    local st = ss:snapshot_text()
    check(st:find("SESSIONS", 1, true) ~= nil
        and st:find("+ New session", 1, true) ~= nil, "session view render")
    local r = sv:handle({ key = "enter" })
    check(r and r.action == "select" and r.id == "s1", "session view select")
    local r2 = SV.new({}, { current = nil, width = 40, height = 8 }):handle({ key = "enter" })
    check(r2 and r2.action == "new", "session view new")
end

-- tui snapshot
do
    local Snap = require("tui.snapshot")
    local Context = require("context")
    local ctx = Context.new({ cwd = "/tmp", model = "m" })
    local txt = Snap.render(ctx, {
        messages = {
            { role = "user", content = "hi" },
            { role = "assistant", content = "hello" },
        },
        text = "draft",
        width = 50,
        height = 12,
    })
    check(txt:find("lite TUI", 1, true) ~= nil, "tui snapshot hint")
    check(txt:find("hi", 1, true) ~= nil and txt:find("hello", 1, true) ~= nil,
        "tui snapshot transcript")
    check(txt:find("draft", 1, true) ~= nil, "tui snapshot composer")
end

-- scheduler (unattended wake)
do
    local S = require("core.scheduler")
    local fired, last_run = 0, nil
    local s = S.new({
        every = 10,
        task = "check ci",
        start_at = 100,
        can = function() return true end,
        submit = function(_, run) fired = fired + 1; last_run = run end,
    })
    check(s:tick(105) == false, "scheduler not due")
    check(s:tick(110) == true and fired == 1 and last_run == 1, "scheduler due")
    check(s:tick(110) == false, "scheduler no duplicate")
    check(s:tick(125) == true and fired == 2, "scheduler next")
    s.max_runs = 2
    check(s:tick(140) == false, "scheduler max runs")
    local p = s:build_prompt(3)
    check(p:find("Task: check ci", 1, true) ~= nil
        and p:find("Scheduled wake #3", 1, true) ~= nil, "scheduler prompt")

    local blocked = S.new({
        every = 1, task = "x", start_at = 0,
        can = function() return false end,
        submit = function() error("should not submit") end,
    })
    check(blocked:tick(10) == false, "scheduler blocked")
end

-- scheduler persistence
do
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local Memory = require("core.memory")
    local S = require("core.scheduler")

    local mem = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local s = S.new({
        every = 5, task = "x", start_at = 0, memory = mem,
        can = function() return true end, submit = function() end,
    })
    s:tick(5)
    s:set_answer("done")
    mem:close()

    local mem2 = assert(Memory.new({ dir = dir, max_mb = 16 }))
    local s2 = S.new({ every = 5, task = "x", start_at = 0, memory = mem2 })
    s2:load()
    check(s2.runs == 1 and s2.last_answer == "done", "scheduler persisted")
    mem2:close()
    os.execute("rm -rf " .. shq(dir))
end

-- 工具输出裁剪：head+tail 双端保留
do
    local Tools = require("core.tools")
    check(type(Tools.limit_output) == "function", "limit_output exported")
    check(Tools.BASH_MAX_OUT >= 32 * 1024, "bash cap >= 32KB")

    -- 未超限时逐字节原样返回
    local small = "abc\ndef\n"
    check(Tools.limit_output(small, 1024) == small, "limit_output passthrough")

    -- 超限：头、尾、marker 都在；编译错误常出现在尾部
    local body = string.rep("HEAD\n", 500) .. string.rep("MID\n", 20000)
        .. "TAIL: error: undefined symbol foo\n"
    local out = Tools.limit_output(body, Tools.BASH_MAX_OUT)
    check(#out <= Tools.BASH_MAX_OUT + 200, "limit_output respects cap")
    check(out:sub(1, 4) == "HEAD", "limit_output keeps head")
    check(out:find("TAIL: error", 1, true) ~= nil, "limit_output keeps tail")
    check(out:find("truncated", 1, true) ~= nil, "limit_output marks truncation")
    check(#out < #body, "limit_output actually shrinks")
end

-- 状态栏缓存命中率
do
    local Status = require("tui.status")
    local Ctx = require("context")
    local ctx = Ctx.new({ api_key = "x" })
    local captured
    local screen = { line = function(_, _, text) captured = text end }
    Status.render(screen, 24, 120, ctx, { mem = 1, cache = 0.8712 })
    check(captured:find("cache:87%%") ~= nil, "status cache pct")
    Status.render(screen, 24, 120, ctx, { mem = 1 })
    check(captured:find("cache:", 1, true) == nil, "status hides unknown cache")

    -- 上下文占用：只有接近触发线（>=60%）才显示，避免状态栏噪声
    Status.render(screen, 24, 120, ctx, { mem = 1, ctxeng = { used = 40000, line = 54400 } })
    check(captured:find("ctx:74%%") ~= nil, "status shows context pressure")
    Status.render(screen, 24, 120, ctx, { mem = 1, ctxeng = { used = 5000, line = 54400 } })
    check(captured:find("ctx:", 1, true) == nil, "status hides low context pressure")
    Status.render(screen, 24, 120, ctx, { mem = 1, ctxeng = nil })
    check(captured:find("ctx:", 1, true) == nil, "status hides ctxeng without probe")
end

-- 鼠标拖选 + 复制
do
    local S = require("tui.screen")
    local s = S.new(20, 4)
    s:put(1, 1, "hello world")
    s:put(1, 2, "second line")
    s:set_selection(1, 7, 2, 6)
    check(s:has_selection(), "screen selection set")
    check(s:selection_text() == "world\nsecond", "screen selection text: " .. s:selection_text())
    check(s:render():find("\27[7m", 1, true) ~= nil, "screen selection highlight")
    s:clear_selection()
    check(not s:has_selection() and s:selection_text() == "", "screen selection cleared")
    check(s:render():find("\27[7m", 1, true) == nil, "screen selection highlight cleared")

    -- 反向拖拽（右下 → 左上）要归一化
    s:set_selection(2, 6, 1, 7)
    check(s.sel.y0 == 1 and s.sel.x0 == 7 and s.sel.y1 == 2 and s.sel.x1 == 6,
          "screen selection normalize")

    -- 宽字符：选区按屏幕列，不按压缩字符数组
    local s2 = S.new(20, 2)
    s2:put(1, 1, "中a中")
    s2:set_selection(1, 1, 1, 5)
    check(s2:selection_text() == "中a中", "screen selection wide chars: " .. s2:selection_text())

    -- 行尾空白裁掉，首尾空行去掉
    s:set_selection(1, 1, 4, 20)
    check(s:selection_text() == "hello world\nsecond line",
          "screen selection trims: " .. s:selection_text())
    s:resize(30, 6)
    check(not s:has_selection(), "screen resize drops selection")

    local U = require("tui.utf8")
    check(U.len("中a") == 2 and U.len("") == 0, "utf8 len chars")

    -- 输入层：SGR 鼠标按下 / 拖拽 / 松手 / 右键 / 滚轮
    local I = require("tui.input")
    local inp = I.new()
    local evs = inp:feed("\27[<0;5;3M")
    check(#evs == 1 and evs[1].key == "mouse" and evs[1].action == "press"
          and evs[1].button == 0 and evs[1].x == 5 and evs[1].y == 3, "input mouse press")
    evs = inp:feed("\27[<32;9;4M")
    check(#evs == 1 and evs[1].action == "drag" and evs[1].x == 9 and evs[1].y == 4,
          "input mouse drag")
    evs = inp:feed("\27[<0;9;4m")
    check(#evs == 1 and evs[1].action == "release" and evs[1].button == 0, "input mouse release")
    evs = inp:feed("\27[<2;1;1M")
    check(#evs == 1 and evs[1].action == "press" and evs[1].button == 2,
          "input mouse right button passthrough")
    evs = inp:feed("\27[<64;3;3M")
    check(#evs == 1 and evs[1].key == "wheel" and evs[1].dy == 1, "input wheel down")
    evs = inp:feed("\27[<65;3;3M")
    check(#evs == 1 and evs[1].key == "wheel" and evs[1].dy == -1, "input wheel up")

    -- 选区状态机（剪贴板打桩，不碰系统命令）
    local clip = require("tui.clipboard")
    local orig_copy = clip.copy
    local copied
    clip.copy = function(text) copied = text; return true, "stub" end
    local Mouse = require("tui.mouse")
    local ms = S.new(20, 5)
    ms:put(1, 1, "hello world")
    local m = Mouse.new(ms)
    local bounds = { top = 1, bottom = 5 }
    check(m:handle({ key = "mouse", action = "press", button = 0, x = 1, y = 1 }, bounds) == "begin",
          "mouse begin")
    check(ms:has_selection(), "mouse press selects")
    check(m:handle({ key = "mouse", action = "drag", button = 0, x = 6, y = 1 }, bounds) == "update",
          "mouse drag updates")
    check(m:handle({ key = "mouse", action = "release", button = 0, x = 6, y = 1 }, bounds) == "copy",
          "mouse release copies")
    check(copied == "hello", "mouse copied: " .. tostring(copied))
    check(not ms:has_selection(), "mouse clears selection after copy")
    check((m.message or ""):find("已复制", 1, true) ~= nil, "mouse copy message")

    -- 单击不复制
    copied = nil
    m:handle({ key = "mouse", action = "press", button = 0, x = 2, y = 1 }, bounds)
    check(m:handle({ key = "mouse", action = "release", button = 0, x = 2, y = 1 }, bounds) == nil,
          "mouse click no copy")
    check(copied == nil, "mouse click no clipboard")

    -- 右键忽略
    check(m:handle({ key = "mouse", action = "press", button = 2, x = 2, y = 1 }, bounds) == nil,
          "mouse right button ignored")

    -- 正文区外不开始选择；拖拽仍夹到边界
    m:handle({ key = "mouse", action = "press", button = 0, x = 2, y = 1 },
             { top = 1, bottom = 3 })
    local before = ms.sel and ms.sel.y0
    check(m:handle({ key = "mouse", action = "press", button = 0, x = 2, y = 4 },
                   { top = 1, bottom = 3 }) == nil, "mouse ignores press outside")
    check(ms.sel and ms.sel.y0 == before, "mouse outside press keeps selection")
    m:handle({ key = "mouse", action = "drag", button = 0, x = 99, y = 99 },
             { top = 1, bottom = 3 })
    check(ms.sel and ms.sel.y1 == 3, "mouse drag clamps to bounds")

    m:cancel()
    check(not ms:has_selection(), "mouse cancel clears")
    clip.copy = orig_copy
end

-- 工具失败要回传「原发参数 + schema 必填项」，退出码翻译成语义
do
    local Tools = require("core.tools")
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p " .. shq(dir))
    local t = Tools.new({ cwd = dir })

    check(Tools.exit_note(0) == "" and Tools.exit_note(nil) == "", "exit note zero")
    check(Tools.exit_note(124):find("timed out", 1, true) ~= nil, "exit note 124")
    check(Tools.exit_note(124, 3600):find("(3600s)", 1, true) ~= nil,
        "exit note 124 names the real budget")
    check(Tools.exit_note(127):find("command not found", 1, true) ~= nil, "exit note 127")
    check(Tools.exit_note(3) == "\n[exit 3]", "exit note other")

    -- bash 的 timeout 参数：缺省 120，夹到 [1, LITE_BASH_MAX]，夹了要能说出来
    check(Tools.bash_sec(nil) == Tools.BASH_SEC, "bash timeout defaults to BASH_SEC")
    check(Tools.bash_sec(300) == 300, "bash timeout honours a known duration")
    local capped, was_capped = Tools.bash_sec(99999)
    check(capped == Tools.BASH_MAX and was_capped, "bash timeout clamps to BASH_MAX")
    check(Tools.bash_sec(0) == 1, "bash timeout has a floor of 1s")
    local clamped = t:execute("bash", { command = "echo hi", timeout = 99999 })
    check(clamped:find("hi", 1, true) ~= nil, "bash timeout run still returns output")
    check(clamped:find("clamped to", 1, true) ~= nil, "bash says when the timeout got clamped")

    -- background：模型把布尔写成字符串也要认，只认 == true 会静默退回前台
    check(Tools.flag(true) and Tools.flag("true") and Tools.flag("1") and Tools.flag(1),
        "tools flag truthy")
    check(not Tools.flag(false) and not Tools.flag(nil) and not Tools.flag("false"),
        "tools flag falsy")

    -- background：立刻返回 pid + log + rc，命令在调用返回后继续跑
    local bg = t:execute("bash", { command = "echo bg-hi; exit 7", background = "true" })
    check(bg:find("background job started", 1, true) ~= nil, "bash background started")
    local bglog, bgrc = bg:match("log: (%S+)"), bg:match("exit code: (%S+)")
    check(bglog ~= nil and bgrc ~= nil, "bash background reports log/rc paths")
    local code
    for _ = 1, 50 do
        local f = io.open(bgrc, "rb")
        if f then code = (f:read("*l") or ""):match("%-?%d+"); f:close() end
        if code then break end
        os.execute("sleep 0.1")
    end
    check(code == "7", "bash background writes exit code: " .. tostring(code))
    local bf = io.open(bglog, "rb")
    local btxt = bf and (bf:read("*a") or "") or ""
    if bf then bf:close() end
    check(btxt:find("bg-hi", 1, true) ~= nil, "bash background logs output")
    check(t:execute("bash", { command = "", background = true })
        :find("background needs command", 1, true) ~= nil, "bash background needs command")

    local out = t:execute("bash", { command = "exit 3" })
    check(out:find("[exit 3]", 1, true) ~= nil, "bash reports exit code")
    local nf = t:execute("bash", { command = "definitely_not_a_command_xyz" })
    check(nf:find("command not found", 1, true) ~= nil, "bash 127 note")
    check(nf:find("exit 127", 1, true) ~= nil, "bash 127 code")

    local req = t:required_args("edit")
    check(req[1] == "path" and req[2] == "old" and req[3] == "new", "required args edit")

    local bad = t:execute("edit", { path = "a.txt", old = "x" })
    check(bad:find("required: path, old, new", 1, true) ~= nil, "error hint required")
    check(bad:find("old=x", 1, true) ~= nil, "error hint args sent")
    local miss = t:execute("edit", {})
    check(miss:find("required: path, old, new", 1, true) ~= nil, "error hint empty args")

    local okout = t:execute("write", { path = "ok.txt", content = "hi" })
    check(okout:find("%[tool ") == nil, "no hint on success")
    os.execute("rm -rf " .. shq(dir))
end

-- agent：工具参数 JSON 坏掉时回传原始串 + 必填项
do
    local Context = require("context")
    local Agent = require("core.agent")
    local ctx = Context.new({ cwd = "/tmp", max_turns = 3 })
    local calls = 0
    local provider = {
        stream = function()
            calls = calls + 1
            if calls == 1 then
                return { role = "assistant", content = "", tool_calls = { {
                    id = "c1", type = "function",
                    ["function"] = { name = "bash", arguments = '{"command":' },
                } } }
            end
            return { role = "assistant", content = "done" }
        end,
    }
    local tools = {
        schemas = function() return {} end,
        required_args = function(_, name) return name == "bash" and { "command" } or {} end,
        execute = function() return "should not run" end,
    }
    local session = { append = function() end, save = function() end }
    local agent = Agent.new(ctx, provider, tools, session)
    agent:run("hi")
    local res = ctx.session.messages[4].content
    check(res:find("invalid tool arguments JSON", 1, true) ~= nil, "agent bad json error")
    check(res:find('{"command":', 1, true) ~= nil, "agent bad json raw args")
    check(res:find("required: command", 1, true) ~= nil, "agent bad json required")
end

-- helper/search.lua + helper/fetch.lua（DeepSeek Search/Fetch 插件）
do
    local cjson = require("cjson")
    local hdir = root .. "/helper"
    local calls, queue = {}, {}
    local real_http = package.loaded["core.http"]
    package.loaded["core.http"] = {
        post_stream = function(url, headers, body)
            calls[#calls + 1] = { url = url, body = body, auth = headers and headers[1] }
            local r = table.remove(queue, 1) or { 0, 200, "{}" }
            return r[1], r[2], r[3]
        end,
    }
    local env = { helper_dir = hdir, cwd = root }
    local ok_search, Search = pcall(dofile, hdir .. "/search.lua")
    local ok_fetch, Fetch = pcall(dofile, hdir .. "/fetch.lua")
    package.loaded["core.http"] = real_http

    check(ok_search and type(Search) == "table" and type(Search.run) == "function"
        and Search.schema.name == "search", "search plugin loads with schema")
    check(ok_fetch and type(Fetch) == "table" and type(Fetch.run) == "function"
        and Fetch.schema.name == "fetch", "fetch plugin loads with schema")
    check(type(Search.schema.parameters.required) == "table"
        and Search.schema.parameters.required[1] == "query", "search schema requires query")
    check(Fetch.schema.parameters.properties.url ~= nil, "fetch schema has url property")

    -- 参数校验在任何网络调用之前就失败
    local before = #calls
    check(Search.run({}, env):find("required: query", 1, true) ~= nil, "search rejects empty query")
    check(Search.run({ query = string.rep("x", 129) }, env):find("128", 1, true) ~= nil,
        "search rejects overlong query")
    check(Search.run({ query = "ok", count = 99 }, env):find("1-50", 1, true) ~= nil,
        "search rejects bad count")
    check(Fetch.run({}, env):find("required: url", 1, true) ~= nil, "fetch rejects missing url")
    check(Fetch.run({ url = "example.com/a" }, env):find("absolute http", 1, true) ~= nil,
        "fetch rejects relative url")
    check(Fetch.run({ url = "https://u:p@example.com/x" }, env):find("credentials", 1, true) ~= nil,
        "fetch rejects credential url")
    check(#calls == before, "validation failures never hit the network")

    -- 有 key 时的成功/失败路径
    -- 注入 key：本机 LuaJIT 无 os.setenv，临时包 os.getenv（结束时还原）
    local real_getenv = os.getenv
    local fake_env = {}
    os.getenv = function(k)
        if k == "DEEPSEEK_API_KEY" or k == "LITE_DEEPSEEK_API_KEY" then return fake_env[k] end
        return real_getenv(k)
    end
    package.loaded["core.http"] = {
        post_stream = function(url, headers, body)
            calls[#calls + 1] = { url = url, body = body, auth = headers and headers[1] }
            local r = table.remove(queue, 1) or { 0, 200, "{}" }
            return r[1], r[2], r[3]
        end,
    }
    -- env.getenv 是插件桥的权威读取器（生产= core.config.env，进程环境→.env 合并）。
    -- 夹具必须给，否则 lib 会回落到真 .env，把「没有 key」这条断言冲掉。
    local function fake_getenv(k) return fake_env[k] end
    local env2 = { helper_dir = hdir, cwd = root, getenv = fake_getenv }
    local Search2 = dofile(hdir .. "/search.lua")
    local Fetch2 = dofile(hdir .. "/fetch.lua")

    -- 没 key：明确报缺 key，不发请求
    local n0 = #calls
    check(Search2.run({ query = "x" }, env2):find("DEEPSEEK_API_KEY", 1, true) ~= nil,
        "search reports a missing API key")
    check(#calls == n0, "missing key means no request")

    -- 有 key
    fake_env.DEEPSEEK_API_KEY = "sk-unit"

    queue = { { 0, 200, cjson.encode({ results = {
        { title = "Alpha", url = "https://a.example/1", rerank_score = 2.5, authority = 3,
          date = "2026-01-02T00:00:00Z", site_name = "A", summary = "A summary", snippet = "snip" },
        { title = "Beta", url = "https://b.example/2", rerank_score = 1.1, snippet = "b snip" },
    } }) } }
    local out = Search2.run({ query = "hello", count = 2, ori_question = "q?", need_content = true }, env2)
    check(out:find("2 result", 1, true) ~= nil, "search renders result count")
    check(out:find("https://a.example/1", 1, true) ~= nil and out:find("A summary", 1, true) ~= nil,
        "search renders url and summary")
    check(out:find("score 2.50", 1, true) ~= nil, "search renders rerank score")
    local last = calls[#calls]
    check(last.url == "https://api.deepseek.com/v1/tools/search", "search posts to the documented path")
    check(last.auth == "Authorization: Bearer sk-unit", "search sends bearer auth")
    local sent = cjson.decode(last.body)
    check(sent.count == 2 and sent.query == "hello" and sent.need_content == true
        and sent.ori_question == "q?", "search forwards count/query/need_content/ori_question")

    queue = { { 0, 200, '{"results":[]}' } }
    check(Search2.run({ query = "zzz" }, env2):find("no results", 1, true) ~= nil, "search reports empty results")

    n0 = #calls
    queue = { { 0, 408, "timeout" }, { 0, 429, "slow" }, { 0, 500, "boom" } }
    local r429 = Search2.run({ query = "x" }, env2)
    check(#calls - n0 == 3, "search retries 3 times on 408/429/5xx")
    check(r429:find("gave up after 3 attempts", 1, true) ~= nil, "search reports retry exhaustion")

    n0 = #calls
    queue = { { 0, 402, "no money" }, { 0, 200, "{}" } }
    check(Search2.run({ query = "x" }, env2):find("HTTP 402", 1, true) ~= nil, "search surfaces 402")
    check(#calls - n0 == 1, "search does not retry 402")

    queue = { { 0, 200, cjson.encode({ title = "Doc", content = "# Hi\nbody" }) } }
    local fo = Fetch2.run({ url = "https://a.example/doc" }, env2)
    check(fo:find("# Doc", 1, true) ~= nil and fo:find("body", 1, true) ~= nil,
        "fetch renders title and markdown body")
    check(calls[#calls].url == "https://api.deepseek.com/v1/tools/fetch", "fetch posts to the documented path")

    queue = { { 0, 404, "nope" } }
    check(Fetch2.run({ url = "https://a.example/doc" }, env2):find("HTTP 404", 1, true) ~= nil,
        "fetch surfaces 404")
    queue = { { 0, 200, "<html>oops</html>" } }
    check(Fetch2.run({ url = "https://a.example/doc" }, env2):find("non-JSON", 1, true) ~= nil,
        "fetch rejects non-JSON 200")
    queue = { { 7, 0, "couldn't connect" }, { 7, 0, "couldn't connect" },
        { 7, 0, "couldn't connect" } }
    check(Fetch2.run({ url = "https://a.example/doc" }, env2):find("curl failed", 1, true) ~= nil,
        "fetch reports transport failure")

    os.getenv = real_getenv
    package.loaded["core.http"] = real_http
end

-- 规范：密钥只走环境变量。仓库里出现字面量 key 就是事故（会跟 git 一起飞出去）
do
    local leaked = {}
    local function scan(dir)
        local p = io.popen("find " .. shq(dir) .. " -name '*.lua' -not -path '*/dist/*' 2>/dev/null")
        for f in p:lines() do
            local fh = io.open(f, "r")
            if fh then
                local n = 0
                for line in fh:lines() do
                    n = n + 1
                    -- sk- 后跟 24+ 字符的 base62 才是真 key；sk-test / sk-... 这类占位放过
                    if line:find("sk%-%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w%w") then
                        leaked[#leaked + 1] = f .. ":" .. n
                    end
                end
                fh:close()
            end
        end
        p:close()
    end
    scan(root .. "/helper")
    scan(root .. "/lua")
    check(#leaked == 0, "no hardcoded api key in helper/ or lua/ ("
        .. (#leaked > 0 and table.concat(leaked, ", ") or "clean") .. ")")
end

-- x11/xdo 归入 lua/ffi（与 cache/image/magick/ocr 同一层）
do
    check(loadfile(root .. "/lua/ffi/x11.lua") ~= nil, "load lua/ffi/x11.lua")
    check(loadfile(root .. "/lua/ffi/xdo.lua") ~= nil, "load lua/ffi/xdo.lua")
    local stale = {}
    for _, f in ipairs({ "x11.lua", "xdo.lua" }) do
        local fh = io.open(root .. "/automation/" .. f, "r")
        if fh then fh:close(); stale[#stale + 1] = f end
    end
    check(#stale == 0, "automation/*.lua moved into lua/ffi ("
        .. (#stale > 0 and table.concat(stale, ", ") or "clean") .. ")")
    local seen = {}
    for _, name in ipairs({ "tools/see.lua", "tools/lite-lua", "tools/package.sh",
        "lua/core/prompt.lua", "AGENTS.md", "README.md", "design.md" }) do
        local f = io.open(root .. "/" .. name, "r")
        if f then
            local body = f:read("*a"); f:close()
            if body:find("automation/x", 1, true) or body:find("automation/?.lua", 1, true)
                or body:find('"x11"', 1, true) or body:find("$ROOT/automation", 1, true) then
                seen[#seen + 1] = name
            end
        end
    end
    check(#seen == 0, "no stale automation/x11 reference ("
        .. (#seen > 0 and table.concat(seen, ", ") or "clean") .. ")")
    local x11 = io.open(root .. "/lua/ffi/x11.lua", "r")
    local x11body = x11 and x11:read("*a") or ""
    if x11 then x11:close() end
    check(x11body:find('require("ffi.xdo")', 1, true) ~= nil, "ffi/x11 requires ffi.xdo")
end

-- codesearch：从 /opt/my_db 迁移的索引/调用图/数据流/语义检索。
-- 缺 liblite_codesearch.so（没装 tokenizers 静态库）时整块跳过。
do
    local okc, CS = pcall(require, "ffi.codesearch")
    check(okc, "codesearch ffi loads")
    if okc and CS.available then
        local base = os.tmpname()
        os.remove(base)
        os.execute("mkdir -p " .. shq(base .. "/repo/sub"))
        local function put(path, body)
            local f = assert(io.open(path, "w"))
            f:write(body); f:close()
        end
        -- 多行函数：chunk 才会带函数体，调用图/数据流/向量内容才有意义。
        put(base .. "/repo/a.c", [[
#include <stdio.h>
static int helper_add(int a, int b) {
    return a + b;
}
int shared_util(int v) {
    return v + 1;
}
int compute_total(int x) {
    int y = helper_add(x, 3);
    return y * 2;
}
int main(void) {
    return compute_total(4) + shared_util(1);
}
]])
        put(base .. "/repo/sub/b.c", [[
int shared_util(int v);
struct scale_ops { int (*scale)(int); };
int scale(int v) {
    return v * 10 + shared_util(v);
}
int apply_via_ops(struct scale_ops *o, int v) {
    return o->scale(v);
}
]])
        -- 同目录里再放一个「文件名是 b.c 后缀」的兄弟文件：exact 按 chunk key 过滤时
        -- 必须按 '/' 分段对齐，否则查 sub/b.c 会把 sub/ab.c 的 chunk 一起端上来。
        put(base .. "/repo/sub/ab.c", [[
int only_ab(int v) {
    return v - 7;
}
]])

        local dir = base .. "/analysis"
        local kv = base .. "/kv"
        local ns = "/code/unit_cs"

        local r = CS.index({ repo = base .. "/repo", analysis_dir = dir, workers = 1 })
        check(r and r.ok, "codesearch index")
        local st = CS.check(dir)
        check(st and st.files["chunks_meta.jsonl"].exists
            and st.files["chunks_meta.jsonl"].lines >= 4, "codesearch chunks")

        check((CS.word_freq(dir) or {}).ok, "codesearch word_freq")
        check((CS.callgraph(dir) or {}).ok, "codesearch callgraph")
        check((CS.dataflow(dir) or {}).ok, "codesearch dataflow")
        check((CS.import(dir, ns, kv, false) or {}).ok, "codesearch import")

        local sym = CS.query({ query = "compute_total", repo = ns, type = "symbol",
            kv_dir = kv, analysis_dir = dir })
        check(sym and sym.results and #sym.results >= 1
            and sym.results[1].name == "compute_total", "codesearch symbol")
        check(sym and sym.results[1].content and
            sym.results[1].content:find("helper_add", 1, true) ~= nil,
            "codesearch symbol returns chunk content")

        -- 同文件同名符号撞 chunk 键：symbols/<name> 有两条不同行，chunks/<file>/<name>
        -- 只有一份（内核 rust atomic.rs 两处 pub fn xchg）。必须返回两条不同行号的命中，
        -- 且行号对不上的 chunk 不能拿来充数 —— 否则同一行会返回两遍、位置还是错的。
        do
            local dupkv = base .. "/kv_dup"
            local CH = require("ffi.cache")
            local h = CH.open(dupkv, 8 * 1024 * 1024)
            check(h ~= nil, "codesearch dup kv opens")
            if h then
                local dns = "/code/unit_dup"
                CH.set(h, dns .. "/symbols/dupfn",
                    '[' .. '{"name":"dupfn","kind":"function","file":"/p/x.rs","line":10},'
                    .. '{"name":"dupfn","kind":"function","file":"/p/x.rs","line":40}' .. ']')
                CH.set(h, dns .. "/chunks/p/x.rs/dupfn",
                    '{"name":"dupfn","file":"/p/x.rs","kind":"function",'
                    .. '"line_start":40,"line_end":44,"content":"fn dupfn(){}"}')
                CH.close(h)
                local dq = CS.query({ query = "dupfn", repo = dns, type = "symbol", kv_dir = dupkv })
                local dres = (dq and dq.results) or {}
                local seen, duped = {}, false
                for _, e in ipairs(dres) do
                    local ln = e.line or e.line_start
                    if seen[ln] then duped = true end
                    seen[ln] = true
                end
                check(#dres == 2 and not duped,
                    "codesearch symbol same-file dup keeps distinct lines")
            end
        end

        -- exact 落文件：<ns>/chunks/sub/b.c 与「文件 + 写错符号」两种写法都必须只命中
        -- sub/b.c 自己的 chunk（不能因整段子串匹配把同目录 sub/ab.c 也带出来）。
        local function exact_names(q)
            local r = CS.query({ query = q, repo = ns, type = "exact",
                kv_dir = kv, analysis_dir = dir, max_results = 20 })
            local names, files = {}, {}
            for _, item in ipairs(r and r.results or {}) do
                names[#names + 1] = tostring(item.name)
                files[#files + 1] = tostring(item.file)
            end
            return names, files, #(r and r.results or {})
        end
        local en, ef, ec = exact_names(ns .. "/chunks/sub/b.c")
        local clean_file, has_ab = ec > 0, false
        for i = 1, ec do
            if en[i] == "only_ab" then has_ab = true end
            if not ef[i]:find("sub/b.c", 1, true) then clean_file = false end
        end
        check(clean_file and not has_ab, "codesearch exact chunks path keeps one file")
        local tn, tf, tc = exact_names(ns .. "/chunks/sub/b.c/oops_typo")
        local typo_ok = tc > 0
        for i = 1, tc do
            if tn[i] == "only_ab" or not tf[i]:find("sub/b.c", 1, true) then typo_ok = false end
        end
        check(typo_ok, "codesearch exact symbol typo falls back to same file")

        local ctx = CS.query({ query = "compute_total", repo = ns, type = "context",
            kv_dir = kv, analysis_dir = dir, depth = 2 })
        local callers = ctx and ctx.context and ctx.context.callers or {}
        local callees = ctx and ctx.context and ctx.context.callees or {}
        local caller_hit, callee_hit = false, false
        for _, v in ipairs(callers) do if v.name == "main" then caller_hit = true end end
        for _, v in ipairs(callees) do if v.name == "helper_add" then callee_hit = true end end
        check(caller_hit and callee_hit, "codesearch context callers/callees")

        -- 间接调用标注：o->scale() 只能按裸名挂边，必须标 indirect + via
        local sctx = CS.query({ query = "scale", repo = ns, type = "context",
            kv_dir = kv, analysis_dir = dir })
        local scalls = sctx and sctx.context and sctx.context.callers or {}
        local indirect_ok = false
        for _, v in ipairs(scalls) do
            if v.name == "apply_via_ops" and v.indirect == true and v.via == "o" then
                indirect_ok = true
            end
        end
        check(indirect_ok, "codesearch indirect call marked (via o)")

        -- context 也吃 path_prefix：shared_util 的 caller 横跨根目录(main)与 sub/(scale)
        local function ctx_callers(prefix)
            local r = CS.query({ query = "shared_util", repo = ns, type = "context",
                kv_dir = kv, analysis_dir = dir, path_prefix = prefix })
            local names = {}
            local calls = r and r.context and r.context.callers or {}
            for _, v in ipairs(calls) do names[#names + 1] = tostring(v.name) end
            table.sort(names)
            return names, #calls, r
        end
        local all_n = ctx_callers(nil)
        check(#all_n >= 2, "codesearch context callers span dirs")
        local sub_n, sub_cnt, sub_r = ctx_callers("sub/")
        check(sub_cnt == 1 and sub_n[1] == "scale", "codesearch context path_prefix keeps sub/")
        local fo = sub_r and sub_r.stats and sub_r.stats.filtered_out
        check(fo ~= nil and tonumber(fo.callers) >= 1, "codesearch context path_prefix reports dropped")
        local root_n, root_cnt = ctx_callers("arch/absent")
        check(root_cnt == 0 and #root_n == 0, "codesearch context path_prefix can empty out")

        local df = CS.dataflow_query("compute_total", kv, ns, 10)
        local dfv = df and df.results and df.results[1] or {}
        check(dfv.kind == "function" and (dfv.var_count or 0) > 0,
            "codesearch dataflow function vars")
        local dfvar = CS.dataflow_query("y", kv, ns, 10)
        local dfvv = dfvar and dfvar.results and dfvar.results[1] or {}
        check(dfvv.kind == "variable" and #(dfvv.funcs or {}) > 0,
            "codesearch dataflow variable flow")

        local caps = CS.check(dir)
        if caps and caps.models and caps.models.jina_onnx and caps.models.onnxruntime then
            local v = CS.vectorize(dir, "jina", "unit_cs")
            check(v and v.ok, "codesearch vectorize")
            local hf = io.open(dir .. "/vectors/code_local_unit_cs.jina.hash", "rb")
            check(hf ~= nil, "codesearch incremental hash sidecar")
            if hf then hf:close() end
            local v2 = CS.vectorize(dir, "jina", "unit_cs")
            check(v2 and v2.ok, "codesearch vectorize incremental reuse")
            local s = CS.query({ query = "add two numbers", repo = ns, type = "search",
                kv_dir = kv, analysis_dir = dir, max_results = 5 })
            local hit = false
            for _, item in ipairs(s and s.results or {}) do
                if item.name == "helper_add" then hit = true end
            end
            check(hit, "codesearch semantic search")

            -- path_prefix：sub/ 下只有 scale/apply_via_ops；带前缀后结果必须全落在 sub/
            local sp = CS.query({ query = "scale multiply value", repo = ns,
                type = "search", kv_dir = kv, analysis_dir = dir, max_results = 5,
                path_prefix = "sub/" })
            local all_sub, any_hit = true, false
            for _, item in ipairs(sp and sp.results or {}) do
                any_hit = true
                if not (item.file and item.file:find("sub/", 1, true)) then all_sub = false end
            end
            check(any_hit and all_sub, "codesearch path_prefix filters subtree")
        else
            check(true, "codesearch semantic search skipped (model missing)")
        end

        os.execute("rm -rf " .. shq(base))
    end
end

-- tui watchdog（监工模式）的用例随模式本身删了：模块已不存在，
-- 现在要验的是「敲 #监工模式 会被拦住并报已删除」，见下面 modes 那段。

-- memdb：共享记忆库（append-only jsonl，多 agent 各写各的文件）
do
    local Memdb = require("core.memdb")
    local dir = "/tmp/lite-memdb-unit-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
    os.execute("rm -rf " .. shq(dir))

    check(Memdb.append({ key = "a", text = "" }, { dir = dir }) == nil, "memdb rejects empty text")
    check(Memdb.append({ key = "", text = "x" }, { dir = dir }) == nil, "memdb rejects empty key")

    check(Memdb.append({ key = "port", text = "ollama 端口 11434" }, { dir = dir, origin = "box-a" }) == true,
        "memdb append ok")
    Memdb.append({ key = "other", text = "webdav 曲库在 5005" }, { dir = dir, origin = "box-b", ts = 200 })
    -- 同一句事实被另一个 agent 又写一遍（key 不同）：读的时候只出一条
    Memdb.append({ key = "port-copy", text = "ollama 端口 11434" }, { dir = dir, origin = "box-c", ts = 100 })

    local rows = Memdb.scan({ dir = dir })
    check(#rows == 3, "memdb scan sees every agent file")
    local origins = {}
    for _, r in ipairs(rows) do origins[r.origin] = true end
    check(origins["box-a"] and origins["box-b"] and origins["box-c"], "memdb scan keeps origin")

    local hits, scanned = Memdb.search("ollama 端口", 5, { dir = dir })
    check(scanned == 3, "memdb search reports scanned")
    check(#hits == 1, "memdb search dedupes same text")
    check(hits[1] and hits[1].origin == "box-c", "memdb dedupe keeps earliest copy")
    check(#(select(1, Memdb.search("webdav 5005", 5, { dir = dir }))) == 1, "memdb search matches cjk+ascii")
    check(#(select(1, Memdb.search("完全无关的词", 5, { dir = dir }))) == 0, "memdb search drops non-matches")

    local newest = Memdb.search("", 2, { dir = dir })
    check(#newest == 2 and newest[1].ts >= newest[2].ts, "memdb empty query = newest first")

    -- 半行 / 手滑：坏行跳过，不影响其它行
    local f = io.open(dir .. "/box-broken.jsonl", "a")
    f:write('{"k":"half","v":"写到一半\nnot-json\n{"k":"ok","v":"完整的一条"}\n')
    f:close()
    local rows2 = Memdb.scan({ dir = dir })
    check(#rows2 == 4, "memdb scan skips torn lines")
    check(Memdb.stats({ dir = dir }).entries == 4, "memdb stats counts entries")

    os.execute("rm -rf " .. shq(dir))
end

-- serve：reboot/shutdown 的收工判据（TUI 有 loop 收尾点，serve 只能自己判）
do
    local Serve = require("core.serve")
    check(Serve.stop_reason(nil) == nil, "serve stop_reason: no settings = keep running")
    check(Serve.stop_reason({}) == nil, "serve stop_reason: empty settings = keep running")
    check(Serve.stop_reason({ reboot = true }) == "reboot", "serve stop_reason: reboot")
    check(Serve.stop_reason({ exit = true }) == "exit", "serve stop_reason: shutdown")
    check(Serve.stop_reason({ exit = true, reboot = true }) == "exit",
        "serve stop_reason: shutdown wins over reboot")
end

-- serve 的 HTTP 前端（core/serve_http.lua）：两个端点 GET /health + POST /prompt
do
    local Http = require("core.serve_http")
    check(Http.looks_like_http("GET /health HTTP/1.1\r\n") == true, "http sniff: GET")
    check(Http.looks_like_http("POST /prompt HTTP/1.1\r\n") == true,
        "http sniff: POST")
    check(Http.looks_like_http('{"type":"submit","text":"hi"}\n') == false,
        "http sniff: jsonl frame is not http")
    check(Http.looks_like_http("") == false, "http sniff: empty buffer")
    check(Http.looks_like_http(nil) == false, "http sniff: nil buffer")

    local req = Http.parse("GET /health?x=1 HTTP/1.1\r\nHost: a\r\nAccept: */*\r\n\r\n")
    check(req and req.method == "GET" and req.path == "/health" and req.query == "x=1",
        "http parse: request line + query")
    check(req and req.headers["host"] == "a", "http parse: headers lowercased")

    local body = '{"prompt":"hi"}'
    local raw = "POST /prompt HTTP/1.1\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body
    local r1, e1 = Http.parse(raw:sub(1, 20))
    check(r1 == nil and e1 == "more", "http parse: partial head = more")
    local r2, e2 = Http.parse(raw:sub(1, #raw - 2))
    check(r2 == nil and e2 == "more", "http parse: partial body = more")
    local r3 = Http.parse(raw)
    check(r3 and r3.method == "POST" and r3.body == body, "http parse: full body")

    local bad, berr = Http.parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n")
    check(bad == nil and tostring(berr):find("chunked") ~= nil,
        "http parse: chunked rejected")

    check(Http.authorized == nil, "http: no auth layer (local/lan use)")

    local resp = Http.json(200, { ok = true })
    check(resp:find("^HTTP/1.1 200 OK\r\n") == 1, "http json: status line")
    check(resp:find("Content-Length: 11", 1, true) ~= nil, "http json: content-length")
    check(resp:find("Access%-Control%-Allow%-Origin: %*") ~= nil, "http json: cors")
    check(resp:find('{"ok":true}', 1, true) ~= nil, "http json: body")

    -- POST /prompt 的请求体：JSON prompt 优先，裸文本也认
    check(Http.prompt_of('{"prompt":"看下磁盘"}') == "看下磁盘", "prompt: json prompt")
    check(Http.prompt_of('{"text":"跑测试"}') == "跑测试", "prompt: text alias")
    check(Http.prompt_of("裸文本指令") == "裸文本指令", "prompt: raw body")
    local none, nerr = Http.prompt_of('{"prompt":""}')
    check(none == nil and type(nerr) == "string", "prompt: empty = error")
    local empty, eerr = Http.prompt_of("")
    check(empty == nil and type(eerr) == "string", "prompt: no body = error")

    local nf = Http.not_found("/v1/chat/completions")
    check(nf:find("^HTTP/1.1 404 Not Found\r\n") == 1, "http 404: status line")
    -- cjson 会把 `/` 转义成 `\/`，所以这里只查不含斜杠的片段
    check(nf:find("only GET", 1, true) ~= nil and nf:find("prompt", 1, true) ~= nil,
        "http 404: points at /prompt")
    check(nf:find('"ok":false', 1, true) ~= nil, "http error: ok=false")

end

-- serve 探活去抖：单次采样不当判决，凑满 N 次连续空闲才 wake
do
    local W = require("core.serve_watch")

    -- 纯判定
    local d, why = W.decide(3, 3, 0, 0)
    check(d == "wake" and type(why) == "string", "probe decide: all idle = wake")
    check(W.decide(3, 2, 1, 0) == "busy", "probe decide: one busy = busy")
    check(W.decide(3, 0, 3, 0) == "busy", "probe decide: all busy = busy")
    check(W.decide(3, 0, 0, 3) == "unreachable", "probe decide: no answer = unreachable")
    check(W.decide(3, 2, 0, 1) == "unstable", "probe decide: idle+timeout = unstable")

    -- 采样流：僵尸/卡住的那一次不该被单点判死
    local w = W.new({ samples = 3, interval = 0 })
    check(w:feed({ ok = true, shell = true }) == nil, "probe feed: busy sample no verdict")
    check(w:feed({ ok = true }) == nil, "probe feed: idle sample no verdict")
    check(w:feed({ ok = true }) == "busy", "probe feed: busy then idle = busy")
    check(w:exit_code() == W.BUSY, "probe exit: busy = 3")

    -- 一次超时打断空闲序列 → unstable（不唤醒，但也别当成还在干活）
    local w1 = W.new({ samples = 3, interval = 0 })
    w1:feed({ ok = false, err = "timeout" })
    w1:feed({ ok = true })
    check(w1:feed({ ok = true }) == "unstable", "probe feed: timeout then idle = unstable")
    check(w1:exit_code() == W.UNSTABLE, "probe exit: unstable = 5")

    local w2 = W.new({ samples = 3, interval = 0 })
    w2:feed({ ok = true })
    w2:feed({ ok = true })
    check(w2:feed({ ok = true }) == "wake", "probe feed: 3 idle = wake")
    check(w2:exit_code() == W.OK, "probe exit: wake = 0")
    check(#w2.trace == 3 and w2.trace[3].ok == true, "probe trace: keeps samples")
    -- 成功采样不带 err（`ok and nil or x` 惯用法会把它写成 x，踩过）
    check(w2.trace[1].err == nil, "probe trace: idle sample has no err")

    local w3 = W.new({ samples = 2, interval = 0 })
    w3:feed({ ok = false, err = "curl rc=28: timeout" })
    check(w3:feed({ ok = false, err = "timeout" }) == "unreachable", "probe feed: 2 down")
    check(w3:exit_code() == W.UNREACHABLE, "probe exit: unreachable = 4")
    check(w3.trace[1].err == "curl rc=28: timeout", "probe trace: keeps error")

    -- samples=1 也该成立（单次采样 = 无去抖，直给结论）
    local w4 = W.new({ samples = 1, interval = 0 })
    check(w4:feed({ ok = true }) == "wake", "probe samples=1: idle = wake")

    -- 端口号非法时 run 直接拒绝（host:port 解析在 main.lua，这里只验 port 必填）
    local okrun, err = pcall(W.run, "127.0.0.1", nil, { samples = 1 })
    check(okrun == false and tostring(err):find("port") ~= nil, "probe run: port required")
end

-- trace/render 覆盖率：分母必须是阻塞总权重，不是 incl_w 求和
-- （包含权重沿调用链层层累加，求和会把总量放大到吓人的倍数，百分比才会 >100%）
do
    local R = dofile(root .. "/lua/trace/render.lua")
    local svg = os.tmpname()
    local j = {
        unit = "ms", frame_dir = "root-first",
        overall = { blocked_ms = 4000 },
        top = {
            { stack = "a;b;c", total_ms = 2000, count = 4 },
            { stack = "a;b", total_ms = 1000, count = 2 },
            { stack = "a", total_ms = 1000, count = 2 },
        },
    }
    local okr, d = R.render("rank", j, svg, "t")
    check(okr == true, "trace render rank ok")
    check(type(d) == "table" and d.coverage <= 100.0,
        "trace render rank coverage <= 100%")
    -- 同一个函数名在多个栈里出现，热力图的包含权重也必须按采样总权重归一
    local okh, dh = R.render("heat", j, svg, "t")
    check(okh == true and dh.total == 4000, "trace render heat total = 阻塞总权重")
    os.remove(svg)
end

-- trace 插件层：参数归一（build_argv）与摘要（summary）都是纯函数，直接测
do
    local T = dofile(root .. "/helper/trace.lua")
    local function argv(a)
        local r = T.build_argv(a)
        local s = table.concat(r, " ")
        return s
    end

    -- count：探针必填、duration 夹紧、ring_size 不自动加
    local s = argv({ mode = "count", probe = "kprobe:do_sys_openat2", duration = 0.01 })
    check(s:find("--mode count", 1, true) ~= nil and s:find("--probe kprobe:do_sys_openat2", 1, true) ~= nil,
        "trace build_argv count probe")
    check(s:find("--duration 0.1", 1, true) ~= nil, "trace build_argv duration floor")
    check(s:find("--ring-size", 1, true) == nil, "trace build_argv count keeps default ring")
    check(argv({ mode = "count", probe = "x", duration = 999 }):find("--duration 120", 1, true) ~= nil,
        "trace build_argv duration ceil")

    -- 出图三档默认 64 页 ring（sched_switch 高频，8 页必溢出）
    for _, m in ipairs({ "oncpu", "offcpu", "folded" }) do
        local s2 = argv({ mode = m, probe = "tracepoint:sched:sched_switch" })
        check(s2:find("--ring-size 64", 1, true) ~= nil, "trace build_argv " .. m .. " default ring 64")
    end
    check(argv({ mode = "offcpu", probe = "p", ring_size = 16 }):find("--ring-size 16", 1, true) ~= nil,
        "trace build_argv explicit ring wins")

    -- latency 要 entry+exit；缺了报可自修的错
    local ok, err = pcall(T.build_argv, { mode = "latency", entry = "a" })
    check(ok == false and tostring(err):find("entry", 1, true) ~= nil, "trace build_argv latency needs entry+exit")

    -- 未知 mode 的报错要带上收到的值，模型才知道改什么
    local ok2, err2 = pcall(T.build_argv, { mode = "hotness", probe = "p" })
    check(ok2 == false and tostring(err2):find("mode=", 1, true) ~= nil, "trace build_argv unknown mode error")

    -- perfmap 动作要在 schema 里（采自己时靠它把 JIT 帧叫成 lua文件:行 [trN]）
    local has_pm = false
    for _, v in ipairs(T.schema.parameters.properties.action.enum or {}) do
        if v == "perfmap" then has_pm = true end
    end
    check(has_pm, "trace schema has perfmap action")

    -- 架构无关：syscall 号必须按 ffi.arch 查表。arm64 上写死 298/310 会调到别的系统调用，
    -- 表现成 EBADF/EINVAL 而不是「架构不支持」。(a) 表里有 arm64 241/270；
    -- (b) --syscheck 输出的 arch 与本机 jit.arch 一致、号对得上。
    local ef = assert(io.open(root .. "/lua/trace/engine.lua", "r"))
    local esrc = ef:read("*a")
    ef:close()
    check(esrc:find("arm64%s*=%s*{%s*perf%s*=%s*241,%s*vm_readv%s*=%s*270") ~= nil,
        "trace SYS_NR arm64 = perf 241 / process_vm_readv 270")
    local jit = require("jit")
    local want = ({ x64 = { 298, 310 }, x86 = { 336, 347 },
                    arm64 = { 241, 270 }, arm = { 364, 376 } })[jit.arch]
    if want then
        local h = io.popen(shq(root .. "/tools/lite-lua") .. " "
            .. shq(root .. "/lua/trace/engine.lua") .. " --syscheck 2>&1")
        local out = h and h:read("*a") or ""
        local rc = h and h:close()
        local a, pn, vn = out:match("^(%S+)%s+(%S+)%s+(%S+)")
        check((rc == true or rc == 0) and a == jit.arch
            and tonumber(pn) == want[1] and tonumber(vn) == want[2],
            "trace --syscheck " .. jit.arch .. " -> " .. want[1] .. "/" .. want[2]
            .. "，实际 " .. (out:gsub("%s+$", "")))
    end

    -- summary：各模式一句话 + 顶层条目，不崩
    local S = require("trace.summary")
    check(S.render("count", { probes = { "p" }, count = 10, duration = 1, rate = 10 })
        :find("10 次", 1, true) ~= nil, "trace summary count")
    local lat = S.render("latency", {
        probes = { "e" }, events = 4, paired = 4, unpaired = 0,
        overall = { count = 4, avg_us = 2, p50_us = 1, p99_us = 5, max_us = 6 },
        top = { { key = "openat", count = 4, avg_us = 2, p99_us = 5 } },
    })
    check(lat:find("p99=5us", 1, true) ~= nil and lat:find("openat", 1, true) ~= nil,
        "trace summary latency top")
    check(S.render("offcpu", { events = 10, matched = 9, blocked = 3, unmatched = 1 })
        :find("阻塞=3", 1, true) ~= nil, "trace summary offcpu")
    check(S.render("oncpu", { freq = 99, events = 1000, stacks = 20 })
        :find("99Hz", 1, true) ~= nil, "trace summary oncpu")
    check(S.render("folded", { events = 500, stacks = 7 }):find("500", 1, true) ~= nil,
        "trace summary folded")
    check(S.render("count", nil):find("没给出", 1, true) ~= nil, "trace summary bad json")
end

-- trace/jitmap：JIT trace → /tmp/perf-<pid>.map（Linux perf 认的地址表）
-- engine 的 perf_map() 早就读它，缺的一直是**写**的一侧；这里成对验：
-- 写出来的行必须能被 engine 的 `^(%x+)%s+(%x+)%s+(.+)$` 认下来，名字要带 [trN]。
do
    local jm = require("trace.jitmap")
    local tmp = (os.getenv("TMPDIR") or "/tmp") .. "/lite-jitmap-test.map"
    os.remove(tmp)
    local st = jm.start({ path = tmp, quiet = true })
    check(st and st.on == true, "jitmap start")
    check(jm.enabled() == true, "jitmap enabled")

    -- 造几条真 trace（不 mock：地址只有 JIT 给得出）
    local function spin(n) local s = 0 for i = 1, n do s = s + math.sqrt(i) end return s end
    for _ = 1, 3 do spin(20000) end
    local wrote, info = jm.write()
    check(wrote == true and info and info.traces >= 1, "jitmap write traces")

    local f = io.open(tmp, "r")
    check(f ~= nil, "jitmap map file exists")
    local lines, bad, named = 0, 0, 0
    if f then
        for line in f:lines() do
            lines = lines + 1
            -- 与 engine.perf_map() 同一条正则，格式对不上就等于没写
            local a, sz, nm = line:match("^(%x+) (%x+) (.+)$")
            if not a or tonumber(sz, 16) == 0 then bad = bad + 1 end
            if nm and nm:match("%[tr%d+%]$") then named = named + 1 end
        end
        f:close()
    end
    check(lines >= 1 and bad == 0, "jitmap lines parse like engine perf_map")
    check(named >= 1, "jitmap names carry [trN]")

    -- 读文件/解析这段自己也会 JIT：on_trace 会再写一次（trace 变多），所以两边**不可能**相等。
    -- 反过来 `s.traces >= lines` 也不成立 —— 只要这段代码把 trace 缓存挤到 flush，
    -- 所有 mcode 立刻作废、flush 处理器整表重写成 0 行，status.traces 就掉到 lines 以下
    -- （就是这条断言偶发红的原因）。只断言能用得上的不变量：status 结构 + 存活计数。
    local s = jm.status()
    check(s.on == true and s.writes >= 1 and s.traces >= 1, "jitmap status")

    -- 盘上内容必须是「某次扫描视角下的真地址」：不能是拼写残行、不能重复、不能是垃圾。
    --
    -- 为什么不是「⊆ 当前 live」：LuaJIT 的**单条 root flush**（lj_trace_flush /
    -- lj_trace_flushproto → trace_flushroot，third_party/luajit/src/lj_trace.c:235）
    -- 根本不发 "flush" 事件，只有整表 flushall 才发。所以判 live 的瞬间可能有 trace
    -- 刚被静默回收，盘上那条地址在「写之前」那次扫描里还是活的 —— 拿单次快照做相等
    -- 比较，就是这条断言过去偶发红的根因（maxtrace 压满时更容易复现）。
    -- 真能担保的不变量：盘上每个地址必须出现在「写之前」或「写之后」的某次活 trace 扫描里
    -- （撕裂/交错写留下的半截地址两者都不在），且不许出现重复行（两个 fd 交错写的指纹）。
    local function scan_live()
      local set, n = {}, 0
      for _, t in ipairs(jm.live_traces()) do set[("%x"):format(t.addr)] = true; n = n + 1 end
      return set, n
    end
    local before = scan_live()
    jm.write()
    local disk, dup = {}, 0
    local seen = {}
    local f2 = io.open(tmp, "r")
    if f2 then
        for line in f2:lines() do
            local a = line:match("^(%x+)")
            disk[#disk + 1] = a
            if a and seen[a] then dup = dup + 1 end
            seen[a] = true
        end
        f2:close()
    end
    local after = scan_live()
    local stale, dead = 0, {}
    for _, a in ipairs(disk) do
        if a and not before[a] and not after[a] then stale = stale + 1; dead[#dead + 1] = a end
    end
    check(dup == 0, "jitmap no duplicate map lines" .. (dup > 0 and (" ← " .. dup) or ""))
    check(stale == 0, "jitmap disk lines are real live addrs"
        .. (stale > 0 and (" ← %d/%d 条两次扫描都不在（%s）")
            :format(stale, #disk, table.concat(dead, ",", 1, math.min(#dead, 4))) or ""))

    -- flush 回归：mcode 被复用后旧地址还留在 map 里，perf 会把采样算到别的函数头上
    -- （静默错归因，比丢失更糟）。flush 处理器必须整表重写，所以 flush 之后盘上
    -- 每个地址都仍必须是活 trace —— 不能拿「地址变了」当断言：flush 释放的槽会被新
    -- trace 原地复用，同一地址重新变活是**正确**的。
    local fl = jm.status().flushes
    pcall(function() require("jit").flush() end)
    local s3 = jm.status()
    check(s3.flushes == fl + 1, "jitmap counts flush")
    local fresh = {}
    local f3 = io.open(tmp, "r")
    if f3 then
        for line in f3:lines() do fresh[#fresh + 1] = line:match("^(%x+)") end
        f3:close()
    end
    local afterLive = {}
    local nlive = 0
    for _, t in ipairs(jm.live_traces()) do
        afterLive[("%x"):format(t.addr)] = true
        nlive = nlive + 1
    end
    local stale2 = 0
    for _, a in ipairs(fresh) do
        if not afterLive[a] then stale2 = stale2 + 1 end
    end
    check(stale2 == 0 and #fresh <= nlive, "jitmap flush rewrites map without stale addrs")

    -- 写盘重入回归：live_traces()/拼行这段 Lua 自己会造 trace，start 事件又回头调
    -- write()，两个 fd 交错写同一个临时文件就留下「前半新后半旧」的残行 —— 表现为
    -- perf 把样本算到已死地址（静默错归因），file:line 也随机缺。这里压一段：
    -- 每轮造 trace + write()，盘上必须始终是完整行（末尾换行、三字段可解析）、
    -- 地址不重复，且不留 .tmp. 垃圾。（不断言「⊆ 当前 live」：单条 root flush 不发 hook）
    local torn, dup3, rounds, wrote3 = 0, 0, 300, 0
    for _ = 1, rounds do
        for _ = 1, 2 do spin(2000) end
        local wok = jm.write()
        if wok then wrote3 = wrote3 + 1 end
        local body
        local fz = io.open(tmp, "rb")
        if fz then body = fz:read("*a"); fz:close() end
        if body and #body > 0 then
            if body:sub(-1) ~= "\n" then torn = torn + 1 end
            local seen3 = {}
            for line in body:gmatch("[^\n]+") do
                local a, sz, nm = line:match("^(%x+) (%x+) (.+)$")
                if not a or tonumber(sz, 16) == 0 or nm == "" then
                    torn = torn + 1
                else
                    if seen3[a] then dup3 = dup3 + 1 end
                    seen3[a] = true
                end
            end
        end
    end
    check(wrote3 > 0 and torn == 0,
        "jitmap map file never torn under reentrant writes" .. (torn > 0 and (" ← " .. torn .. " bad lines") or ""))
    check(dup3 == 0, "jitmap stress never duplicates addrs" .. (dup3 > 0 and (" ← " .. dup3) or ""))
    local strays = 0
    local ls = io.popen("ls -1 " .. (os.getenv("TMPDIR") or "/tmp") .. " 2>/dev/null")
    if ls then
        for name in ls:lines() do
            if name:find("lite%-jitmap%-test%.map%.tmp%.") then strays = strays + 1 end
        end
        ls:close()
    end
    check(strays == 0, "jitmap leaves no tmp files behind" .. (strays > 0 and (" ← " .. strays) or ""))

    jm.stop(true)
    local gone = io.open(tmp, "r")
    if gone then gone:close() end
    check(jm.enabled() == false and gone == nil, "jitmap stop removes map")
end

-- charts：54 张卡全部出 demo SVG。手绘笔触最容易出的错是 NaN/Inf 悄悄进了 path 的 d
-- 属性——SVG 仍然合法，浏览器/rsvg 却把整张画成空白或一条线，肉眼很难定位。这里做成
-- 机械检查：每张卡都要出得成 <svg>…</svg>，且数字里不许出现 nan/inf 记号。
do
    local C = require("charts")
    local cards = C.list()
    check(#cards >= 54, "charts registry lists all cards (" .. #cards .. ")")
    local bad, num = {}, {}
    local fams = { parts = true, bars = true, lines = true, dist = true, flow = true, hier = true }
    for _, c in ipairs(cards) do
        check(fams[c.family] == true and type(c.label) == "string" and #c.label > 0,
            "charts card " .. tostring(c.id) .. " has family+label")
        local okc, svg = pcall(C.svg, c.id)
        if not okc or type(svg) ~= "string"
            or not svg:find("^%s*<svg") or not svg:find("</svg>%s*$") then
            bad[#bad + 1] = c.id .. ":" .. tostring(okc and "not-svg" or svg)
        elseif svg:find("[%s,%(]%-?nan[%s,%)]") or svg:find("[%s,%(]%-?inf[%s,%)]") then
            num[#num + 1] = c.id
        end
    end
    check(#bad == 0, "charts every card renders SVG" .. (#bad > 0 and (" ← " .. table.concat(bad, ", ")) or ""))
    check(#num == 0, "charts no nan/inf in path data" .. (#num > 0 and (" ← " .. table.concat(num, ", ")) or ""))

    -- 退化输入：demo 数据清空 / 只剩一条。除零最容易在这里冒 nan，而 demo 全量数据永远
    -- 盖住它——所以按卡跑一遍，仍然不许 nan/inf，也不许抛错。
    local deg = {}
    for _, c in ipairs(cards) do
        local demo = (C.get(c.id) or {}).demo or {}
        if type(demo.data) == "table" and #demo.data > 1 then
            local probes = {
                { "empty", { data = {} } },
                { "one", { data = { demo.data[1] } } },
            }
            for _, p in ipairs(probes) do
                local okd, svg = pcall(C.svg, c.id, p[2])
                if not okd then
                    deg[#deg + 1] = c.id .. "/" .. p[1] .. ":err " .. tostring(svg)
                elseif type(svg) ~= "string" or not svg:find("^%s*<svg") then
                    deg[#deg + 1] = c.id .. "/" .. p[1] .. ":not-svg"
                elseif svg:find("[%s,%(]%-?nan[%s,%)]") or svg:find("[%s,%(]%-?inf[%s,%)]") then
                    deg[#deg + 1] = c.id .. "/" .. p[1] .. ":nan"
                end
            end
        end
    end
    check(#deg == 0, "charts degenerate data stays finite" .. (#deg > 0 and (" ← " .. table.concat(deg, ", ")) or ""))

    -- 轴上的数字：0 别写成 0.00，5 别写成 5.0（原点、时间线起点、表盘下端都用它）
    local K0 = require("charts.kit")
    local fbad = {}
    for v, want in pairs({ [0] = "0", [0.5] = "0.5", [1] = "1", [2.5] = "2.5", [5] = "5",
        [40] = "40", [1000] = "1k", [1200] = "1.2k", [0.07] = "0.07", [-40] = "-40" }) do
        local got = K0.vfmt(v)
        if got ~= want then fbad[#fbad + 1] = v .. "→" .. got .. "(want " .. want .. ")" end
    end
    check(#fbad == 0, "charts vfmt has no trailing zeros"
        .. (#fbad > 0 and (" ← " .. table.concat(fbad, ", ")) or ""))

    -- 比例尺尾巴：K.top 给的是「上界」，一旦小于最大值，点/柱就被画到轴外（scatter 的
    -- (8,10) 档曾把 9 次画到标题上）。机械守住 top(v) >= v 这条不变量，跨 4 个数量级。
    local K = require("charts.kit")
    local lowt = {}
    for _, v in ipairs({ .07, .13, 1, 1.21, 1.22, 2.01, 2.6, 4.01, 5.01, 6.01, 8.01, 9, 9.99,
        10.01, 12.01, 80.01, 99, 999.5, 1234, 9999 }) do
        if K.top(v) < v then lowt[#lowt + 1] = v .. ">" .. K.top(v) end
    end
    check(#lowt == 0, "charts scale top never undershoots max"
        .. (#lowt > 0 and (" ← " .. table.concat(lowt, ", ")) or ""))

    -- 图形别出画：文字有包围盒检查，形状却没人管——点/柱越界正是从这漏出去的。
    -- 只查 path 的 d、circle 的圆心、rect 的四角，留 6px 给刻意的装饰留白。
    local Pen0 = require("charts.pen")
    local outb = {}
    for _, c in ipairs(cards) do
        local oks, svg = pcall(C.svg, c.id)
        if oks then
            local bad2 = nil
            local function hit(x, y) return x < -6 or x > Pen0.W + 6 or y < -6 or y > Pen0.H + 6 end
            for d in svg:gmatch('<path[^>]-d="([^"]*)"') do
                local nums = {}
                for n in d:gmatch("-?%d+%.?%d*") do nums[#nums + 1] = tonumber(n) end
                for i = 1, #nums - 1, 2 do
                    if hit(nums[i], nums[i + 1]) then
                        bad2 = string.format("%.0f,%.0f", nums[i], nums[i + 1]); break
                    end
                end
                if bad2 then break end
            end
            if not bad2 then
                for tag in svg:gmatch("<circle[^>]*>") do
                    local cx, cy = tonumber(tag:match('cx="([-%d%.]+)"')), tonumber(tag:match('cy="([-%d%.]+)"'))
                    if cx and cy and hit(cx, cy) then bad2 = string.format("dot %.0f,%.0f", cx, cy); break end
                end
            end
            if bad2 then outb[#outb + 1] = c.id .. ":" .. bad2 end
        end
    end
    check(#outb == 0, "charts shapes stay inside canvas"
        .. (#outb > 0 and (" ← " .. table.concat(outb, ", ")) or ""))

    -- 文字别出画、别互相压字：<text> 的包围盒按 font-size 粗估（CJK 一字一 em，西文半 em 略宽），
    -- 只查同一行相邻 2px 以上的重叠。图例位置、轴外标签挤在一起都靠这条守着。
    local Pen = require("charts.pen")
    local W, H = Pen.W, Pen.H
    local bad = {}
    for _, c in ipairs(cards) do
        local oks, svg = pcall(C.svg, c.id)
        if oks then
            local tx = {}
            for el in svg:gmatch("<text[^>]*>[^<]*</text>") do
                local x = tonumber(el:match(' x="([%d%.%-]+)"'))
                local y = tonumber(el:match(' y="([%d%.%-]+)"'))
                local size = tonumber(el:match('font%-size="([%d%.%-]+)"')) or 12
                local track = tonumber(el:match('letter%-spacing="([%d%.%-]+)"')) or 0
                local anchor = el:match('text%-anchor="([%a]+)"') or "start"
                local txt = el:match(">([^<]*)</text>") or ""
                if x and y and #txt > 0 and not el:find('transform="rotate') then
                    local w = Pen.textw(txt, size)
                    local n = 0
                    for _ in txt:gmatch("[%z\1-\127\194-\244][\128-\191]*") do n = n + 1 end
                    w = w + track * math.max(0, n - 1)
                    local x0 = anchor == "middle" and (x - w / 2) or anchor == "end" and (x - w) or x
                    tx[#tx + 1] = { x0 = x0, x1 = x0 + w, y0 = y - size * .78, y1 = y + size * .24, t = txt }
                end
            end
            for i, a in ipairs(tx) do
                if a.x1 > W - 2 or a.x0 < 2 or a.y1 > H - 2 or a.y0 < 2 then
                    bad[#bad + 1] = c.id .. ":bleed " .. a.t
                end
                for j = i + 1, #tx do
                    local t = tx[j]
                    local ox = math.min(a.x1, t.x1) - math.max(a.x0, t.x0)
                    local oy = math.min(a.y1, t.y1) - math.max(a.y0, t.y0)
                    if ox > 2 and oy > 2 then bad[#bad + 1] = c.id .. ":overlap " .. a.t .. "|" .. t.t end
                end
            end
        end
    end
    check(#bad == 0, "charts text stays inside and never overlaps"
        .. (#bad > 0 and (" ← " .. table.concat(bad, ", ")) or ""))

    -- 插件层（helper/charts.lua）的动作编排：list/spec/错 id/错 action 都要给出可读结果，
    -- 别让 list 在某个 family 上漏卡、也别让错 id 静默返回空串。
    local P = dofile(root .. "/helper/charts.lua")
    check(type(P.run) == "function" and type(P.schema) == "table", "charts plugin exposes run+schema")
    local txt = P.run({ action = "list" })
    check(type(txt) == "string" and txt:find("共 %d+ 张") ~= nil, "charts list prints count")
    local json = P.run({ action = "list", json = true })
    local okj, arr = pcall(require("cjson").decode, json)
    check(okj and type(arr) == "table", "charts list json decodes")
    local n_json = 0
    for _ in pairs(arr or {}) do n_json = n_json + 1 end
    check(n_json == #cards, "charts list json covers every card (" .. n_json .. "/" .. #cards .. ")")
    local fl = P.run({ action = "list", family = "flow" })
    check(fl:find("流向") ~= nil, "charts list filters by family")
    check(select(1, pcall(P.run, { action = "spec", id = "pie" })) == true, "charts spec pie")
    local oku, erru = pcall(P.run, { action = "spec", id = "nosuch" })
    check(oku == false and tostring(erru):find("没有这张卡") ~= nil, "charts unknown id errors clearly")
    local oka, erra = pcall(P.run, { action = "bogus" })
    check(oka == false and tostring(erra):find("未知 action") ~= nil, "charts unknown action errors clearly")

    -- render 的目标目录不存在时，cairo 只会回一句 "error while writing to output stream"，
    -- 完全看不出是缺目录（54 张全「失败」的元凶）。ensure_dir 在出图前先建目录，
    -- 这里只验目录被建出来——cairo 缺席的机器上 render 会失败，但建目录发生在更早。
    local base = (os.getenv("TMPDIR") or "/tmp") .. "/lite-charts-dirtest"
    os.execute("rm -rf " .. base)
    local deep = base .. "/a/b/pie.png"
    pcall(C.render, "pie", nil, deep)
    local okd = io.open(base .. "/a/b", "r")
    check(okd ~= nil, "charts render creates missing output dirs")
    if okd then okd:close() end
    os.execute("rm -rf " .. base)
end

-- html prepass：opacity / box-shadow / transform:translate 在进 litehtml 之前被改写
-- （每次落盘再标量一个像素，比只验"没崩"更能挡住回归）
do
    local ffi = require("ffi")
    local so = root .. "/build/liblite_html.so"
    local f = io.open(so, "rb")
    if f then
        f:close()
        local bok = pcall(ffi.cdef, [[
            int lite_html_render(const char*, const char*, int, int, double); ]])
        local lib = bok and ffi.load(so) or nil
        ffi.cdef[[
            typedef struct _cairo_surface cairo_surface_t;
            cairo_surface_t *cairo_image_surface_create_from_png(const char *filename);
            int cairo_image_surface_get_width(cairo_surface_t *surface);
            int cairo_image_surface_get_height(cairo_surface_t *surface);
            int cairo_image_surface_get_stride(cairo_surface_t *surface);
            unsigned char *cairo_image_surface_get_data(cairo_surface_t *surface);
            int cairo_surface_status(cairo_surface_t *surface);
            void cairo_surface_destroy(cairo_surface_t *surface);
        ]]
        local cairo = ffi.load("cairo")
        local html = "<html><body style='margin:0;background:#ffffff'>"
            .. "<div style='width:200px;height:60px;margin:10px;background:#ff0000;opacity:.5'></div>"
            .. "<div style='width:200px;height:60px;margin:10px;background:#00ff00;"
            .. "box-shadow:0 0 10px rgba(0,0,255,1)'></div>"
            .. "<div style='width:200px;height:60px;margin:10px;background:#0000ff;"
            .. "transform:translate(40px,0)'></div>"
            .. "</body></html>"
        local out = (os.getenv("TMPDIR") or "/tmp") .. "/lite-prepass-test.png"
        local buf = ffi.new("char[?]", #html + 1, html)
        check(lib ~= nil and lib.lite_html_render(buf, out, 400, 0, 1) == 0, "html render box-shadow html")
        local surf = cairo.cairo_image_surface_create_from_png(out)
        if cairo.cairo_surface_status(surf) == 0 then
            local w, h = cairo.cairo_image_surface_get_width(surf), cairo.cairo_image_surface_get_height(surf)
            local stride = cairo.cairo_image_surface_get_stride(surf)
            local data = cairo.cairo_image_surface_get_data(surf)
            -- premultiplied ARGB32 小端：字节序 B,G,R,A；对白底把 alpha 预制回去
            local function px(x, y)
                if x < 0 or y < 0 or x >= w or y >= h then return 255, 255, 255 end
                local o = y * stride + x * 4
                local b, g, r, a = data[o], data[o + 1], data[o + 2], data[o + 3]
                local u = 255 - a
                return math.floor(r * 255 / 255 + u + 0.5), math.floor(g + u + 0.5), math.floor(b + u + 0.5)
            end
            -- div1 在 y10..70：半透明红叠白 → (255,127,127)
            local r, g, b = px(100, 40)
            check(r > 240 and g > 100 and g < 165 and b > 100 and b < 165, "html prepass opacity")
            -- div2 在 y80..140：左侧 box-shadow 是蓝的（白底上 b 恒 255，看 r/g 被压下去多少）
            local r2, g2, b2 = px(4, 110)
            check(b2 > 240 and g2 < 235 and b2 - g2 > 20 and math.abs(r2 - g2) < 6,
                "html prepass box-shadow painted")
            local sentinel = false
            for y = 0, h - 1, 2 do
                for x = 0, w - 1, 2 do
                    local rr, gg = px(x, y)
                    if rr == 254 and gg == 1 then sentinel = true end
                end
            end
            check(not sentinel, "html prepass sentinel color hidden")
            -- div3 在 y150..210，translate(40px) 后应出现在 x≈50 之后
            local _, _, b3 = px(60, 180)
            local r4 = px(15, 180)
            check(b3 > 200 and r4 > 240, "html prepass translate")
        else
            check(false, "html render png readable")
        end
        cairo.cairo_surface_destroy(surf)
        os.remove(out)
    end
end

-- trace.prof：进程内追踪账本（聚合/直方图/计数/落盘/读回）
do
    local prof = require("trace.prof")
    prof.reset()
    prof.record("t.a", 10, true, 100)
    prof.record("t.a", 30, false, 50)
    prof.record("t.b", 5, true)
    prof.count("t.c", 2)
    prof.hist("t.h", 7)
    local rep = prof.report()
    check(rep:find("t%.a") ~= nil and rep:find("t%.c") ~= nil, "prof report lists spans+counters")
    local snap = prof.report_json()
    check(#snap.spans == 2 and snap.counters["t.c"] == 2, "prof report_json aggregates")
    check(snap.events == 3, "prof report_json counts events")
    local okd, n = prof.dump("/tmp/lite-prof-unit.json")
    check(okd == true and type(n) == "number" and n > 0, "prof dump writes snapshot")
    local back, lerr = prof.load("/tmp/lite-prof-unit.json")
    check(back ~= nil and #back.spans == 2 and back.counters["t.c"] == 2, "prof load reads snapshot")
    check(prof.load("/tmp/lite-prof-unit-missing.json") == nil, "prof load missing file -> nil,err")
    check(type(lerr) == "string" or lerr == nil, "prof load returns reason")
    check(prof.summary_line():find("top=") ~= nil, "prof summary_line")
    -- 空账本不该写文件（省得每次 --once 都留个空 prof.json）
    prof.reset()
    local ok2 = prof.dump("/tmp/lite-prof-empty.json")
    check(ok2 == false, "prof dump skips empty ledger")
    -- 关闭后：记账静默丢弃，report 明确说 disabled，dump 不落盘
    prof.enable(false)
    prof.record("t.off", 99, true)
    check(prof.report():find("disabled") ~= nil, "prof disabled report")
    check(prof.dump("/tmp/lite-prof-off.json") == false, "prof disabled dump refuses")
    prof.enable(true)
    prof.reset()
    os.remove("/tmp/lite-prof-unit.json")
end

-- trace 插件 action=prof（走同进程账本，不走内核）
do
    local mod = dofile(root .. "/helper/trace.lua")
    local prof = require("trace.prof")
    prof.reset()
    prof.record("t.plugin", 4, true)
    local out = mod.run({ action = "prof" }, { cwd = "/tmp" })
    check(type(out) == "string" and out:find("t%.plugin") ~= nil, "trace prof action reads ledger")
    local jout = mod.run({ action = "prof", json = true }, { cwd = "/tmp" })
    local cjson = require("cjson")
    local dj, dec = pcall(cjson.decode, jout)
    check(dj and dec.spans and #dec.spans >= 1, "trace prof action json")
    mod.run({ action = "prof", reset = true }, { cwd = "/tmp" })
    check(prof.report_json().events == 0, "trace prof action reset clears ledger")
end

-- core.setup：盒子的初始化页（填 key → 写 .env）。这里只测纯逻辑与路由，
-- 不真起监听、不真打网络（verify=false），否则回归会依赖外网。
do
    local setup = require("core.setup")
    local tmpdir = shq(os.getenv("TMPDIR") or "/tmp"):gsub("'", "") .. "/lite-setup-test"
    os.execute("rm -rf " .. shq(tmpdir) .. " && mkdir -p " .. shq(tmpdir))
    local envp = tmpdir .. "/.env"

    -- 形状校验：空/短/非法字符/缺前缀都拒，正常 key 过
    check(setup.validate_key("") == nil, "setup reject empty key")
    check(setup.validate_key("sk-short") == nil, "setup reject short key")
    check(setup.validate_key("sk-" .. string.rep("g", 16) .. " " .. string.rep("g", 16)) == nil,
        "setup reject space key")
    check(setup.validate_key("XY-" .. string.rep("a", 32)) == nil, "setup reject no-sk prefix")
    check(setup.validate_key(" sk-" .. string.rep("a", 32) .. " ") ~= nil, "setup accept sk- key")
    check(setup.validate_key("sk-" .. string.rep("a", 300)) == nil, "setup reject long key")

    -- 掩码：头 6 + 尾 4，长度别泄
    -- 假 key 别写成像真的字面量（仓库里不留 sk- 开头的长串），拼出来
    local m = setup.mask("s" .. "k-" .. ("0123456789abcdef"):rep(2))
    check(m:sub(1, 6) == "sk-012" and m:sub(-4) == "cdef" and not m:find("789abc"), "setup mask")
    check(setup.mask("short") == "•••••", "setup mask short")

    -- 写 .env：保留别人的行、就地替换同名键、0600、原子 rename
    local f = assert(io.open(envp, "w"))
    f:write("# 注释\nOTHER=1\nDEEPSEEK_API_KEY=old\nTAIL=2\n")
    f:close()
    local key = "sk-" .. string.rep("1", 32)
    local wok = setup.write_kv(envp, { DEEPSEEK_API_KEY = key }, { order = { "DEEPSEEK_API_KEY" } })
    check(wok == true, "setup write_kv ok")
    local rf = assert(io.open(envp, "r"))
    local text = rf:read("*a")
    rf:close()
    check(text:find("# 注释") ~= nil and text:find("OTHER=1") ~= nil
        and text:find("TAIL=2") ~= nil, "setup write_kv keeps other lines")
    check(text:find(key, 1, true) ~= nil and not text:find("=old"), "setup write_kv replaces key")
    check(#text:gsub("%s", "") == #("#注释OTHER=1DEEPSEEK_API_KEY=" .. key .. "TAIL=2"),
        "setup write_kv no dup")
    local mode = io.popen("stat -c %a " .. shq(envp) .. " 2>/dev/null"):read("*a") or ""
    check(mode:gsub("%s", "") == "600", "setup write_kv mode 0600")
    check(setup.read_key(envp) == key, "setup read_key roundtrip")
    check(setup.read_key(tmpdir .. "/nope.env") == nil, "setup read_key missing file")

    -- 路由：状态页/错误页/405/413/保存生效（verify=false 不联网）
    local ctx = { env_path = envp, verify = false, host = "0.0.0.0:8080", hostname = "box" }
    local r1 = setup.route({ method = "GET", path = "/api/state" }, ctx)
    check(r1:find("200") ~= nil and r1:find('"configured":true') ~= nil, "setup route state configured")
    check(setup.route({ method = "GET", path = "/api/key" }, ctx):find("405") ~= nil, "setup route 405")
    check(setup.route({ method = "POST", path = "/api/key", body = "key=x" }, ctx):find("400") ~= nil,
        "setup route bad key 400")
    check(setup.route({ method = "POST", path = "/api/key", body = string.rep("x", 9000) }, ctx)
        :find("413") ~= nil, "setup route 413")
    check(setup.route({ method = "GET", path = "/zzz" }, ctx):find("404") ~= nil, "setup route 404")

    os.remove(envp)
    local r2 = setup.route({ method = "POST", path = "/api/key",
        body = '{"key":"' .. key .. '","model":"deepseek-chat"}' }, ctx)
    check(r2:find("200") ~= nil and r2:find("sk-111", 1, true) ~= nil, "setup route save json 200")
    check(setup.read_key(envp) == key, "setup route save writes env")
    local r3 = setup.route({ method = "POST", path = "/api/key",
        body = "key=" .. key .. "&model=deepseek-reasoner" }, ctx)
    check(r3:find("200") ~= nil, "setup route save form 200")
    local r4 = setup.route({ method = "POST", path = "/api/key",
        body = "key=" .. key .. "&model=bad model!" }, ctx)
    check(r4:find("200") ~= nil and (setup.read_key(envp) == key), "setup route ignores bad model")

    -- 页面：自包含 HTML，不引外网资源，key 不回显明文
    local page = setup.page({ configured = true, masked = setup.mask(key), host = "0.0.0.0:8080", hostname = "box" })
    check(page:find("<!DOCTYPE html>") ~= nil and page:find("0%.0%.0%.0:8080") ~= nil, "setup page shell")
    check(page:find("http://", 1, true) == nil and page:find("https://", 1, true) == nil,
        "setup page no external url")
    check(page:find(key, 1, true) == nil, "setup page hides raw key")
    -- 空 key 会被 validate_key 拒（400），所以提示不能写「留空则保留原值」——
    -- 那是误导：用户留空提交只会看到报错。这条锁住文案语义。
    check(setup.validate_key("") == nil, "setup empty key rejected")
    check(page:find("留空", 1, true) == nil, "setup page no misleading blank-keeps hint")
    check(page:find("id=\"tip\"") ~= nil, "setup page has tip slot")
    check(setup.route({ method = "HEAD", path = "/index.html" }, ctx):find("200") ~= nil, "setup route HEAD 200")
    check(setup.env_path("/home/u") == "/home/u/.config/lite/.env", "setup env_path default")

    -- 模型不写死：页面只留输入框 + datalist，选项由 /api/models 现取。
    -- deepseek-chat / deepseek-reasoner 已从 /models 消失，写进页面就是坑。
    check(page:find("id=\"model%-list\"") ~= nil, "setup page has datalist")
    check(page:find("<select", 1, true) == nil, "setup page no hardcoded model select")
    check(page:find("deepseek%-chat") == nil and page:find("deepseek%-reasoner") == nil,
        "setup page no stale model names")
    check(page:find("/api/models", 1, true) ~= nil, "setup page fetches models api")
    check(setup.page({ model = "deepseek-v4-pro" }):find('value="deepseek%-v4%-pro"') ~= nil,
        "setup page echoes configured model")
    -- 路由：GET 405、坏 key 400、网络不通时 400+tmodels_failed（不联网也能测）
    check(setup.route({ method = "GET", path = "/api/models" }, ctx):find("405") ~= nil,
        "setup models 405")
    check(setup.route({ method = "POST", path = "/api/models", body = "key=x" }, ctx):find("400") ~= nil,
        "setup models bad key 400")
    local mctx = { env_path = envp, verify = false, base_url = "http://127.0.0.1:1" }
    local mr = setup.route({ method = "POST", path = "/api/models",
        body = '{"key":"sk-' .. string.rep("a", 32) .. '"}' }, mctx)
    check(mr:find("400") ~= nil and mr:find("models_failed", 1, true) ~= nil,
        "setup models network fail 400")
    -- read_env_value：读 model、缺文件返回 nil
    setup.write_kv(envp, { DEEPSEEK_API_KEY = key, DEEPSEEK_MODEL = "deepseek-v4-pro" },
        { order = { "DEEPSEEK_API_KEY", "DEEPSEEK_MODEL" } })
    check(setup.read_env_value(envp, "DEEPSEEK_MODEL") == "deepseek-v4-pro", "setup read_env_value")
    check(setup.read_env_value(envp, "NOPE") == nil, "setup read_env_value missing key")
    check(setup.read_env_value(tmpdir .. "/nope.env", "X") == nil, "setup read_env_value missing file")

    os.execute("rm -rf " .. shq(tmpdir))

    -- netif：本机 IP 现取，不写死。绑通配地址时 URL 里必须是真实网卡地址
    -- （0.0.0.0 浏览器打不开，写死 IP 会被 DHCP 换掉）。
    local netif = require("core.netif")
    local ip = netif.lan_ip()
    check(ip ~= nil and ip:match("^%d+%.%d+%.%d+%.%d+$") ~= nil, "netif lan_ip is ipv4")
    check(ip ~= "127.0.0.1" and not ip:match("^0%."), "netif lan_ip not loopback")
    check(netif.lan_ip() == ip, "netif lan_ip stable")
    check(netif.url(8080, "0.0.0.0") == "http://" .. ip .. ":8080", "netif url wildcard uses lan ip")
    check(netif.url(8080, "::") == "http://" .. ip .. ":8080", "netif url v6 wildcard uses lan ip")
    check(netif.url(9000, "127.0.0.1") == "http://127.0.0.1:9000", "netif url honours bind host")
    check(netif.url(8080):find("0%.0%.0%.0", 1, true) == nil, "netif url never 0.0.0.0")
    local seen = {}
    for _, r in ipairs(netif.ipv4_list()) do
        check(seen[r.ip] == nil, "netif ipv4_list no dup " .. r.ip)
        seen[r.ip] = true
    end
    check(seen[ip] == true, "netif ipv4_list contains lan_ip")
end

-- modes：`#退出`（用户侧）与 `modes` 工具（模型侧）共用一张名字表，先把规范化钉死。
do
    local Modes = require("core.modes")
    local function show(names)
        return names and table.concat(names, ",") or ""
    end
    check(show(Modes.parse(nil)) == "wx,voice", "modes parse nil = all")
    check(show(Modes.parse("")) == "wx,voice", "modes parse empty = all")
    check(show(Modes.parse("all")) == "wx,voice", "modes parse all alias")
    check(show(Modes.parse("全部")) == "wx,voice", "modes parse 全部 alias")
    check(show(Modes.parse("wx")) == "wx", "modes parse short name")
    check(show(Modes.parse("微信模式")) == "wx", "modes parse chinese alias")
    check(show(Modes.parse("监视")) == "", "modes parse unknown rejected")
    local n, e = Modes.parse("voice, wx")
    check(show(n) == "voice,wx", "modes parse comma separated")
    check(Modes.describe(n) == "语音、微信", "modes describe labels")
    local _, err = Modes.parse("监视")
    check(err ~= nil and err:find("unknown mode", 1, true) ~= nil, "modes parse error names options")
    check(show(Modes.parse({ "wx", "wx" })) == "wx", "modes parse dedupes")
    -- 已删除的模式名要给**专门**文案（说清「没了 + 该用什么」），不能只说 unknown mode：
    -- 模型脑子里可能还留着 `#监控`，回一句泛泛的 unknown 它会以为是自己拼错了再猜一遍。
    -- 两个定时注入器（monitor/监控、watchdog/监工）都删了，名字却留在模型/人的记忆里。
    for _, gone in ipairs({ "monitor", "监控", "监控模式",
                            "watchdog", "watch", "监工", "监工模式" }) do
        local gn, ge = Modes.parse(gone)
        check(gn == nil and ge:find("模式已删除", 1, true) ~= nil,
            "modes parse removed mode " .. gone .. " explains itself")
    end

    local gone_msg = Modes.removed_input("#监控 数100个数 --every 5")
    check(gone_msg ~= nil and gone_msg:find("已删除", 1, true) ~= nil,
        "removed_input catches the old monitor command")
    check(Modes.removed_input("#退出监控") ~= nil, "removed_input catches exit-monitor")
    check(Modes.removed_input("#监工模式") ~= nil, "removed_input catches the old watchdog command")
    check(Modes.removed_input("#退出监工") ~= nil, "removed_input catches exit-watchdog")
    check(Modes.removed_input("#退出微信") == nil, "removed_input leaves the live modes alone")
    check(Modes.removed_input("监控") == nil, "removed_input only touches # lines")
    check(Modes.removed_input(nil) == nil, "removed_input tolerates nil")
    -- 边界：名字只有出现在**命令开头**才算（否则一句正常提问会被吃掉）。
    -- 旧实现是 `text:find(key, 1, true)` 子串匹配，`#检查 monitor 状态` 会被判成模式命令。
    check(Modes.removed_input("#Watchdog") ~= nil, "removed_input is case insensitive")
    check(Modes.removed_input("#退出 监工") ~= nil, "removed_input allows verb + space")
    check(Modes.removed_input("#关闭监控模式") ~= nil, "removed_input strips the close verb")
    check(Modes.removed_input("#检查 monitor 状态") == nil,
        "removed_input does not eat a question that merely mentions the name")
    check(Modes.removed_input("#看看 watch 日志") == nil,
        "removed_input is not a substring match")
    check(Modes.removed_input("#监控的话呢") == nil, "removed_input requires a boundary after the name")

    -- 工具侧：没有 TUI（--once / serve）时不能假装关掉了；有回调时把名字表交过去。
    local Tools = require("core.tools")
    local mctx1 = { settings = {}, session = { id = "modes", cwd = "/tmp" } }
    local bare = Tools.new({ cwd = "/tmp", ctx = mctx1 })
    local out = bare:execute("modes", {})
    check(out:find("no TUI", 1, true) ~= nil, "tools modes without tui says so")
    local bad = bare:execute("modes", { mode = "监视" })
    check(bad:find("^error: ") ~= nil and bad:find("unknown mode", 1, true) ~= nil,
        "tools modes bad name errors")

    local seen = nil
    local mctx2 = { settings = {}, session = { id = "modes", cwd = "/tmp" } }
    local t2 = Tools.new({ cwd = "/tmp", ctx = mctx2 })
    t2.ctx.settings.on_mode_off = function(names)
        seen = show(names)
        return "已退出模式：微信"
    end
    local r = t2:execute("modes", { mode = "wx" })
    check(seen == "wx" and r:find("已退出模式", 1, true) ~= nil, "tools modes calls tui hook")
    t2.ctx.settings.on_mode_off = function() error("boom") end
    check(t2:execute("modes", {}):find("^error: ") ~= nil, "tools modes hook error reported")
    check(t2.ctx.settings.exit == nil, "tools modes does not exit the process")

    -- 上下文提示：光在清单里有 modes 不够，开着时必须写「开的是什么 + 用哪个参数关」，
    -- 否则模型不看状态栏、只知道有个工具，或者干脆去 bash 里 kill 轮询进程。
    local pctx = { settings = {} }
    local Prompt = require("core.prompt")
    check(Prompt.runtime_block(pctx, { turn = 1, max_turns = 9 })
        :find("currently ON", 1, true) == nil, "runtime block stays quiet when no mode is on")
    pctx.settings.mode_states = function() return { "wx", "voice" } end
    local rt2 = Prompt.runtime_block(pctx, { turn = 1, max_turns = 9 })
    check(rt2:find("TUI mode(s) currently ON: 微信、语音", 1, true) ~= nil,
        "runtime block names the modes that are on")
    check(rt2:find("`modes` tool", 1, true) ~= nil and rt2:find('"mode":"wx"', 1, true) ~= nil,
        "runtime block says which modes argument terminates them")
    check(rt2:find("`#退出`", 1, true) ~= nil and rt2:find("kill", 1, true) ~= nil,
        "runtime block maps to the user command and forbids kill")
    pctx.settings.mode_states = function() return { "wx" } end
    check(Prompt.runtime_block(pctx, {}):find('{"mode":"wx"}', 1, true) ~= nil,
        "runtime block names the single mode as the modes argument")
    pctx.settings.mode_states = function() return {} end
    check(Prompt.runtime_block(pctx, {}):find("currently ON", 1, true) == nil,
        "runtime block drops the line once every mode is off")
end

-- voice：采集循环活在进程外，最容易骗人的是「灯亮着、人已经死了」——TUI 状态栏说在听，
-- 用户对着空气讲话，日志也不响。核心 voice.lua 原来一条测试都没有，所以只用假 pid 测
-- 那条不该骗人的路径（真麦克风不在单测里碰）：清洗、死亡检测、死因、主动停。
do
    local V = require("core.voice")
    local function trash(s) return s ~= nil and s:gsub("%s+$", "") end
    -- 转写行清洗：SenseVoice 的 [0.0-1.5s] 时间戳与 <unk> 这类尖括号噪声要剥掉
    check(trash(V.clean("  [0.0-1.5s] 帮我 <unk> 看下日志  ")) == "帮我 看下日志",
        "voice clean strips timestamps and tags")
    check(V.clean("...") == nil, "voice clean drops pure punctuation")
    check(V.clean(nil) == nil, "voice clean tolerates nil")

    local tmp = (os.getenv("TMPDIR") or "/tmp")
    local vd = string.format("%s/lite-voice-unit-%d", tmp, os.time())
    os.execute("rm -rf '" .. vd .. "'")
    os.execute("mkdir -p '" .. vd .. "'")
    local lf = io.open(vd .. "/ff.log", "w")
    if lf then lf:write("ffmpeg: [alsa] Device or resource busy\n") lf:close() end
    -- pid 上限之上的号 kill -0 必然不认，等于「跑完就死了」的循环，不依赖时序
    local DEAD = 4194304
    local why
    V.on_stop = function(r) why = r end

    -- 状态只有 V.pid 一个字段（早先还有个恒等于 pid 的 V.handle，已删）
    V.dir, V.pid, V.last_check = vd, DEAD, nil
    check(V.running() == false, "voice running() reports a loop that died on its own")
    check(V.pid == nil, "voice running() clears the dead state")
    check(why ~= nil and why:find("Device or resource busy", 1, true) ~= nil,
        "voice reports the death reason (last log line, not the banner)")

    -- UI 走的是 poll，不是 running：死亡必须在 poll 这条路上就发现，否则一分钟才亮一次
    local ib = io.open(vd .. "/inbox.txt", "w")
    if ib then ib:write("说点什么\n") ib:close() end
    why = nil
    V.dir, V.pid, V.last_check, V.offset = vd, DEAD, nil, 0
    local lines = V.poll()
    check(#lines == 1 and trash(lines[1]) == "说点什么",
        "voice poll still returns the line written before the loop died")
    check(why ~= nil and V.pid == nil, "voice poll notices the death (UI turns the light off)")

    -- 主动关：不算死，不能把死因甩给用户；状态与 stop 文件都要落
    why = "sentinel"
    V.dir, V.pid = vd, DEAD
    check(V.stop() == true, "voice stop returns ok")
    check(io.open(vd .. "/stop", "r") ~= nil, "voice stop writes the stop file")
    check(V.pid == nil, "voice stop clears the state")
    check(why == nil, "voice stop is a deliberate stop, not a death")

    os.execute("rm -rf '" .. vd .. "'")
    V.dir, V.on_stop = nil, nil
end

-- entry
check(loadfile(root .. "/lua/main.lua") ~= nil, "load lua/main.lua")

print(string.format("[unit] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)

