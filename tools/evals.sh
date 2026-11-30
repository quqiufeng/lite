#!/usr/bin/env bash
# 轨迹评测：跑真模型，看「工具选得对不对」而不只看答案。
# 不进 tools/test.sh —— 要花钱、天生 flaky；这里报 pass rate。
#
#   ./tools/evals.sh                 # 全跑
#   ./tools/evals.sh --filter read   # 按名字过滤
#   ./tools/evals.sh --repeat 2      # 每条跑两遍看稳定性
#   ./tools/evals.sh --json          # 机器读
#
# 用例见 evals/cases/。补用例时机：真踩过一次错，把那次形状抄成一条。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export LITE_ROOT="$ROOT"

# key 只活在环境变量 / .env 里：用 lite 自己的 config 合并逻辑判断有没有，
# 不读出来、不打印（进程环境优先，缺失回退 ~/.config/lite/.env）。
if ! "$ROOT/tools/lite-lua" -e 'local c=require("core.config").load(); os.exit((c.api_key and #c.api_key>0) and 0 or 1)' 2>/dev/null; then
    echo "evals: 缺 DEEPSEEK_API_KEY（放进 ~/.config/lite/.env 或 export）" >&2
    exit 2
fi

exec "$ROOT/tools/lite-lua" "$ROOT/tools/evals.lua" "$@"
