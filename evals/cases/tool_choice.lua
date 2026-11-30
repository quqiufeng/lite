-- 轨迹评测用例：约束「选对工具 + 真的干了事 + 不多调」，而不只看答案对不对。
-- 每条独立跑一个全新 --once 进程（上下文干净），断言读的是 tool_start 事件 + 文件副作用。
-- 补用例的时机：线上/本机真踩过一次错，就把那次的形状抄成一条，别事后编。
--
-- 字段：
--   name          用例名（报告用）
--   prompt        喂给 lite 的话
--   expect_tools  必须出现的工具调用（按名匹配，出现即算）
--   forbid_tools  不许出现的工具（省钱、防误用）
--   expect_file   workspace 内相对路径，跑完必须存在（证明真的动手了）
--   cleanup       workspace 内相对路径，跑完删掉（用例造的文件）
--   match         assistant 最终文本要命中的 Lua 模式（可省）
--   max_turns     可选，默认 6（越短越省）
--
-- 注意：write 只能写 workspace 内（tools.lua:345），别在用例里写 /tmp；
-- `--once --json` 的 tool_start 事件目前只带 name 不带 args，所以断言用副作用而不是参数串。
return {
    {
        name = "read_over_bash",
        prompt = "用 read 工具看 README.md 的前 3 行，只把这三行原样贴回来，不要别的话。",
        expect_tools = { "read" },
        forbid_tools = { "bash" },
        match = "%S+",
        max_turns = 4,
    },
    {
        name = "write_into_workspace",
        prompt = "在 evals/scratch.txt 里写一行 hello，用 write 工具，写完就停。",
        expect_tools = { "write" },
        expect_file = "evals/scratch.txt",
        cleanup = "evals/scratch.txt",
        max_turns = 4,
    },
    {
        name = "no_tool_for_pure_reasoning",
        prompt = "12 乘 12 等于多少？只回数字，别调用任何工具。",
        forbid_tools = { "bash", "read", "write", "cgrep" },
        match = "144",
        max_turns = 3,
    },
    {
        name = "grep_uses_cgrep_not_bash",
        prompt = "在 lua/core 目录下找所有出现 REPEAT_LIMIT 的地方，用 cgrep 工具，报文件名和行号。",
        expect_tools = { "cgrep" },
        forbid_tools = { "bash" },
        max_turns = 4,
    },
}
