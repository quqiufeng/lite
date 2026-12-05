#!/usr/bin/env bash
# lite 回归：依赖 + 单元 + CLI + TUI 冒烟。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "== deps =="
"$ROOT/tools/check_deps.sh"

[ -f "$ROOT/build/liblite_cache.so" ] || "$ROOT/tools/build.sh"

echo "== unit =="
# LITE_INSTRUCTIONS_FALLBACK=0：单测要**确定的** system prompt。不关的话，
# cwd=/tmp 会兜底读到 $LITE_ROOT/AGENTS.md（十几 KB），compactor 预算下限
# （floor = overhead*3）被顶高，所有"必然溢出"的压缩/窗口用例全部变"装得下"，
# 报一堆假 FAIL。兜底本身另有专门用例覆盖（见 auto_unit.lua 的 instructions 段）。
LITE_INSTRUCTIONS_FALLBACK=0 "$ROOT/tools/lite-lua" "$ROOT/tools/auto_unit.lua"

echo "== charts =="
# 54 卡 × 坏数据矩阵（空/全 0/单行/负数/1e12/字符串/nan）：崩、出 nan、点数爆炸都算失败。
# 外面套 timeout 是因为坏数据曾把 resample/spline 的循环放大到十亿次（进程挂住），
# 挂住要变成一条 FAIL，而不是把整个回归拖死。
if ! timeout 180 "$ROOT/tools/lite-lua" "$ROOT/tools/charts_check.lua"; then
    echo "FAIL charts.boundary" >&2; exit 1
fi
echo "OK charts"

echo "== html_img =="
# Markdown 图片链路：md_to_html 必须吐 <img>，相对路径按 base_dir（md 所在目录）解析。
# 曾经两条都断（SPAN.IMG 没接 + base_dir 声明顺序踩到全局 nil），用户侧表现就是「pdf 不能插图」。
if ! "$ROOT/tools/lite-lua" "$ROOT/tools/html_img_check.lua"; then
    echo "FAIL html_img" >&2; exit 1
fi

echo "== perfprobe =="
# CPU 采样探针（helper/perfprobe.c）：现场 cc 编 PIE 与 -no-pie 两个 fixture，钉住两件
# 「看起来成功了其实全错」的事：ET_EXEC 的 fileoff→vaddr 归因（否则整表 [nosym]）、
# ok=0 必须带 stage 标签（Lua 里 `not 0` 是假，错误曾被渲染成「0 样本」的成功）。
# 全离线；paranoid 3/4 时 SKIP 而不是 FAIL（环境问题不是回归）。
if ! timeout 120 "$ROOT/tools/lite-lua" "$ROOT/tools/perfprobe_check.lua"; then
    echo "FAIL perfprobe" >&2; exit 1
fi

echo "== trace =="
# engine 两侧符号化（lua/trace/engine.lua）：① kptr_restrict>0 时非 root 读
# /proc/kallsyms 地址全 0，必须退到 /boot/System.map-<release>（--ksym 自检直接问）；
# ② strip -s 的二进制没有 .symtab，只剩 .eh_frame 的 FDE，栈里必须出 sub_<入口>
# 而不是整屏 0x55b3…（用户态那侧要 perf_event_open，走 sudo -n，没权限就 SKIP）。
if ! timeout 120 "$ROOT/tools/lite-lua" "$ROOT/tools/trace_check.lua"; then
    echo "FAIL trace" >&2; exit 1
fi

echo "== http =="
# 无数据超时（LITE_HTTP_LOW_SPEED_TIME）：桩服务端 accept 后一个字节不回（半开，
# 模拟 LB 黑洞 / 进程被 kill 而 socket 还挂着），此时必须在 ~3s 收场且 rc=28，
# 而不是干等 CURLOPT_TIMEOUT 的 300s 然后报含糊的 "Timeout was reached"。
# 同时钉住反面：正常快响应不能被误杀、T=0 时不该提前放弃。
# 全离线（fork 一个纯 libc 桩服务端），不碰真 API，不需要 key。
# 外面套 timeout 是因为这条如果回归，「干等 300s」会变成整条回归挂住 —— 要 FAIL 不要 hang。
if ! timeout 90 "$ROOT/tools/lite-lua" "$ROOT/tools/http_check.lua"; then
    echo "FAIL http.idle_timeout" >&2; exit 1
fi

echo "== wx_watch =="
# 微信「文件传输助手」轮询的纯逻辑（helper/lib/wx_watch.lua）：回执标记 vs 触发前缀
# 同形导致的**自激**（自己的回复被当指令再执行一遍）与 diff 只认尾部后缀。
if ! "$ROOT/tools/lite-lua" "$ROOT/tools/wx_watch_check.lua"; then
    echo "FAIL wx_watch" >&2; exit 1
fi

echo "== live =="
"$ROOT/tools/live_smoke.sh"

echo "== cli =="
OUT="$("$ROOT/tools/run.sh" --check --json || true)"
if ! echo "$OUT" | grep -q '"type":"check"'; then
    echo "FAIL cli.check.json" >&2; exit 1
fi
TMPD="$(mktemp -d)"
OUT="$( cd "$TMPD" && "$ROOT/tools/run.sh" --recall --json anything || true )"
rm -rf "$TMPD"
if ! echo "$OUT" | grep -q '"type":"memory"'; then
    echo "FAIL cli.recall.json" >&2; exit 1
fi
OUT="$(env -u DEEPSEEK_API_KEY HOME=/tmp LITE_ENV_FILE=/dev/null "$ROOT/tools/run.sh" --once --json hi || true)"
if ! echo "$OUT" | grep -q '"type":"error"'; then
    echo "FAIL cli.once.no-key.json" >&2; exit 1
fi

TMPD="$(mktemp -d)"
OUT="$( cd "$TMPD" && env -u DEEPSEEK_API_KEY LITE_CWD="$TMPD" LITE_MEMORY_DIR="$TMPD" \
    "$ROOT/tools/run.sh" --tui --snapshot "$TMPD/snap.txt" --snapshot-text "snapshot text" || true )"
if ! grep -q "lite TUI" "$TMPD/snap.txt" 2>/dev/null; then
    echo "FAIL cli.tui.snapshot" >&2; rm -rf "$TMPD"; exit 1
fi
if ! grep -q "snapshot text" "$TMPD/snap.txt"; then
    echo "FAIL cli.tui.snapshot.text" >&2; rm -rf "$TMPD"; exit 1
fi
OUT="$( cd "$TMPD" && LITE_CWD="$TMPD" LITE_MEMORY_DIR="$TMPD" "$ROOT/tools/run.sh" state --json || true )"
if ! echo "$OUT" | grep -q '"type":"state"'; then
    echo "FAIL cli.state.json" >&2; rm -rf "$TMPD"; exit 1
fi
OUT="$( cd "$TMPD" && LITE_CWD="$TMPD" LITE_MEMORY_DIR="$TMPD" "$ROOT/tools/run.sh" sessions --json || true )"
if ! echo "$OUT" | grep -q '"type":"sessions"'; then
    echo "FAIL cli.sessions.json" >&2; rm -rf "$TMPD"; exit 1
fi
# 共享记忆库：手写一行 jsonl（= 另一个 agent 的 append），确认 --memdb 统计和 --memdb-search 都能读到
TMPD="$(mktemp -d)"
printf '%s\n' '{"k":"port","v":"ollama 端口 11434","o":"box-other","ts":100}' > "$TMPD/box-other.jsonl"
OUT="$(LITE_MEMDB_DIR="$TMPD" "$ROOT/tools/run.sh" --memdb --json || true)"
if ! echo "$OUT" | grep -q '"by_origin":{"box-other":1}'; then
    echo "FAIL cli.memdb.json" >&2; rm -rf "$TMPD"; exit 1
fi
OUT="$(LITE_MEMDB_DIR="$TMPD" "$ROOT/tools/run.sh" --memdb-search "ollama 端口" --json || true)"
if ! echo "$OUT" | grep -q '"origin":"box-other"'; then
    echo "FAIL cli.memdb_search.json" >&2; rm -rf "$TMPD"; exit 1
fi
# 外部 agent 写入口：--remember 只 append 共享库（不需要 mem.lock），
# 写完 --recall --shared 必须能看到；空文本要拒绝（别在库里留空条目）。
OUT="$(LITE_MEMDB_DIR="$TMPD" "$ROOT/tools/run.sh" --remember "外部接入 pin" --key /agent/knowledge/pin --json || true)"
if ! echo "$OUT" | grep -q '"type":"remember"'; then
    echo "FAIL cli.remember.json" >&2; rm -rf "$TMPD"; exit 1
fi
OUT="$(LITE_MEMDB_DIR="$TMPD" "$ROOT/tools/run.sh" --remember "  " --json || true)"
if ! echo "$OUT" | grep -q '"error"'; then
    echo "FAIL cli.remember.empty (空文本应报错)" >&2; rm -rf "$TMPD"; exit 1
fi
OUT="$(cd "$TMPD" && LITE_MEMDB_DIR="$TMPD" LITE_MEMORY_DIR="$TMPD/mem" \
    "$ROOT/tools/run.sh" --recall "外部接入" --shared --json || true)"
if ! echo "$OUT" | grep -q '"shared":1'; then
    echo "FAIL cli.recall.shared (--shared 没并上共享库)" >&2; rm -rf "$TMPD"; exit 1
fi
rm -rf "$TMPD"
echo "OK cli.json"

echo "== cluster =="
# 只验「派活 → 落盘 → 判定」这条链：dry-run 不执行、无 key 时如实报失败（离线可跑）。
TMPD="$(mktemp -d)"
printf 'local\t%s\tnoop\tnokey\n' "$TMPD/w1" > "$TMPD/t.tsv"
OUT="$(LITE_CLUSTER_LITE="$ROOT/tools/run.sh" "$ROOT/tools/cluster.sh" --dry-run "$TMPD/t.tsv" || true)"
if ! echo "$OUT" | grep -q '\[nokey\] local'; then
    echo "FAIL cluster.dry_run" >&2; rm -rf "$TMPD"; exit 1
fi
rc=0
env -u DEEPSEEK_API_KEY LITE_ENV_FILE=/dev/null HOME=/tmp LITE_CLUSTER_LITE="$ROOT/tools/run.sh" \
    "$ROOT/tools/cluster.sh" --out "$TMPD/o" "$TMPD/t.tsv" >"$TMPD/log" 2>&1 || rc=$?
if [ "$rc" -ne 1 ]; then
    echo "FAIL cluster.rc (no-key 任务应让 cluster 以 1 退出，实得 $rc)" >&2
    cat "$TMPD/log" >&2; rm -rf "$TMPD"; exit 1
fi
if ! grep -q '"type":"error"' "$TMPD/o/nokey.jsonl"; then
    echo "FAIL cluster.jsonl (任务输出没落盘)" >&2; rm -rf "$TMPD"; exit 1
fi
rm -rf "$TMPD"
echo "OK cluster"

echo "== plugins =="
OUT="$("$ROOT/tools/run.sh" plugins --json || true)"
if ! echo "$OUT" | grep -q '"name":"lens"'; then
    echo "FAIL plugins.lens (helper/lens.lua not loaded)" >&2
    exit 1
fi
echo "OK plugins.json"

echo "== tui =="
"$ROOT/tools/tui_smoke.sh"

echo "== serve =="
"$ROOT/tools/serve_smoke.sh"

echo "== setup service =="
# dry-run 不碰系统：断言 unit 里该有的开关都在（缺一个就装不出开机自启）
UNIT="$(LITE_SETUP_UNIT_DIR=/dev/null LITE_SETUP_PORT=8080 "$ROOT/tools/setup_service.sh" dry-run 2>&1 || true)"
for pat in "Restart=always" "WantedBy=multi-user.target" "ExecStart=$ROOT/tools/lite setup --host 0.0.0.0 --port 8080" "Type=simple"; do
    if ! echo "$UNIT" | grep -qF "$pat"; then
        echo "FAIL setup.service ($pat 缺了)" >&2
        exit 1
    fi
done
echo "OK setup.service"

echo "== serve service =="
# 盒子断电重启后 8765 要自己回来（serve_up.sh 的 setsid 没有开机钩子）；同样只验 unit 文本。
SUNIT="$(LITE_UNIT_DIR=/dev/null LITE_SERVE_PORT=8765 LITE_SERVE_DIR=/tmp/lite-serve-test "$ROOT/tools/serve_service.sh" dry-run 2>&1 || true)"
for pat in "Restart=always" "WantedBy=multi-user.target" "ExecStart=$ROOT/tools/serve_up.sh --loop" \
           "Type=simple" "KillMode=control-group" "Environment=LITE_SERVE_DIR=/tmp/lite-serve-test" \
           "rm -f /tmp/lite-serve-test/serve.pid"; do
    if ! echo "$SUNIT" | grep -qF "$pat"; then
        echo "FAIL serve.service ($pat 缺了)" >&2
        exit 1
    fi
done
echo "OK serve.service"

echo "== done =="
