-- helper/lib/voice_tts.lua — 本地 TTS，无网络。两条后端链：
--   piper  (VITS, 自带 libonnxruntime) : zh_CN-huayan-medium / en_US-lessac-medium
--   sherpa-onnx (静态二进制)           : zh-baker (Matcha 3步, 快且自然)
-- 环境变量（都可不设：下面每一项默认都按**多路径候选**探测，本机/123 各命中各的）
--   LITE_PIPER_ROOT     piper 二进制目录（候选：$LITE_HOME/third_party/piper、/opt/piper、~/piper）
--   LITE_PIPER_MODELS   声音模型目录（候选：~/models/piper、$LITE_HOME/models/piper、/data/models/piper）
--   LITE_SHERPA_BIN     sherpa-onnx-offline-tts 的**目录或完整路径**
--                       （候选：$LITE_HOME/third_party/sherpa-onnx、/opt/sherpa-onnx/bin、~/sherpa-onnx/bin）
--   LITE_SHERPA_MODELS  sherpa 模型根（候选：~/models/sherpa、$LITE_HOME/models/sherpa、/data/models）
--   LITE_TTS_VOICE      默认声音（不给 voice 时按语言自动选**真能用的**那个）
--   LITE_TTS_DEV        放音设备，默认 plughw:2,0（USB 声卡 LC2100）
-- 声音：zh-baker(Matcha, 123) / zh-kokoro,en-kokoro(Kokoro 多语, 本机) / piper(*.onnx)
-- 实测（A53 ×4）：piper 0.9x 实时；zh-baker RTF≈1.0（MeloTTS 因 RTF≈7.2 已删，2026-11-29）
local function home() return os.getenv("HOME") or "/root" end

-- helper/ 自身的目录：源码树、安装版、盒子三处都能推出来（见 helper/lib/paths.lua 头注释）。
-- 只用来找本仓库自带的附属文件（ttssrc/ttscli.py 之类），不参与模型/二进制定位。
-- 本文件在 helper/lib/ 下（不是插件），往上一级才是 helper/。
local HELPER = (function()
    local src = ((debug.getinfo(1, "S") or {}).source or ""):gsub("^@", "")
    local dir = src:match("^(.*)/[^/]+$")
    if dir then
        if dir:match("/lib$") then
            local up = dir:match("^(.*)/[^/]+$")
            if up then return up end
        end
        return dir
    end
    return os.getenv("LITE_HELPER_DIR") or (home() .. "/helper")
end)()
local function helper_file(rel) return HELPER .. "/" .. rel end

local function strip(p) return (tostring(p):gsub("/+$", "")) end

local function envdir(name, def)
    local d = os.getenv(name)
    if d and d ~= "" then return strip(d) end
    return def
end

local function exists(p)
    local f = io.open(p, "rb")
    if f then f:close(); return true end
    return false
end

-- 多路径候选：**环境变量优先**（设了就照用，不存在也不另找——否则用户永远看不到
-- 自己写错的那个路径），否则按顺序取第一个真有的。
-- marker 给目录用：目录里得真有这个文件才算数（空目录/残留目录不算）。
-- 这样同一份代码在本机（/opt + /data/models）和 123 盒子（$LITE_HOME + ~/models）
-- 都是「按存在性挑」，不靠谁去设环境变量。
local function pick(list, marker)
    for _, p in ipairs(list) do
        p = strip(p)
        if exists(marker and (p .. "/" .. marker) or p) then return p end
    end
    return strip(list[1])
end

local LITE_HOME_DIR = envdir("LITE_HOME", home() .. "/.local/share/lite")

local function piper_root()
    return envdir("LITE_PIPER_ROOT", pick({
        LITE_HOME_DIR .. "/third_party/piper",
        "/opt/piper",
        home() .. "/piper",
    }, "piper"))
end

local function piper_models()
    return envdir("LITE_PIPER_MODELS", pick({
        home() .. "/models/piper",
        LITE_HOME_DIR .. "/models/piper",
        "/data/models/piper",
    }))
end

-- LITE_SHERPA_BIN 历史上是「目录」（再拼 /sherpa-onnx-offline-tts）；
-- 现在也直接认完整二进制路径，免得为了换个布局再造一个变量。
local function sherpa_bin()
    local e = os.getenv("LITE_SHERPA_BIN")
    if e and e ~= "" then
        e = strip(e)
        if e:match("sherpa%-onnx%-offline%-tts$") then return e end
        return e .. "/sherpa-onnx-offline-tts"
    end
    return pick({
        LITE_HOME_DIR .. "/third_party/sherpa-onnx/sherpa-onnx-offline-tts",
        "/opt/sherpa-onnx/bin/sherpa-onnx-offline-tts",
        home() .. "/sherpa-onnx/bin/sherpa-onnx-offline-tts",
        "/usr/local/bin/sherpa-onnx-offline-tts",
    })
end

-- 老变量仍然有效（LITE_SHERPA_MODELS 指定模型根），默认按布局猜。
local function sherpa_models()
    return envdir("LITE_SHERPA_MODELS", pick({
        home() .. "/models/sherpa",
        LITE_HOME_DIR .. "/models/sherpa",
        "/data/models",
    }))
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function run(cmd, own_stdin)
    -- 默认必须 </dev/null：io.popen 的子进程会继承本进程的 stdin(终端)。
    -- piper/sherpa/ffmpeg 一旦去读 stdin 就会永久阻塞，表现为「tts 工具卡死」。
    -- own_stdin=true 表示 cmd 自己已经把 stdin 重定向到普通文件了：
    -- 此时不能再追加 < /dev/null —— 重定向从左到右解析、最后一个生效，
    -- 追加会把前面的 < 文件顶掉，piper 读到 EOF 直接退出（合成失败 exit nil）。
    local p = io.popen(cmd .. (own_stdin and " 2>&1" or " 2>&1 < /dev/null"), "r")
    if not p then return nil, "popen failed" end
    local out = p:read("*a") or ""
    local ok, how, code = p:close()
    return out, ok and nil or ("exit " .. tostring(code or how))
end

local function json_esc(s)
    return (tostring(s):gsub('[%z\1-\31\\"]', function(c)
        if c == '"' then return '\\"' end
        if c == "\\" then return "\\\\" end
        if c == "\n" then return "\\n" end
        if c == "\r" then return "\\r" end
        if c == "\t" then return "\\t" end
        return string.format("\\u%04x", c:byte())
    end))
end

-- sherpa 侧声音表：每项给**多个候选目录**，第一个真有模型文件的生效。
-- 本机命中 /data/models，123 命中 ~/models/sherpa，谁都不用设环境变量。
--   matcha zh-baker : 123 盒子（Matcha 3步）
--   kokoro          : 多语模型；中文靠 lexicon-zh.txt，无需额外词典
local function sherpa_voices()
    local root = sherpa_models()
    local sherpa = home() .. "/models/sherpa"
    local kokoro = {
        root .. "/kokoro-multi-lang-v1_0",
        "/data/models/kokoro-multi-lang-v1_0",
        sherpa .. "/kokoro-multi-lang-v1_0",
    }
    return {
        ["zh-baker"] = {
            kind = "matcha", label = "中文女声·Matcha 3步（快，自然）", langs = "zh",
            dirs = { root .. "/matcha-icefall-zh-baker", sherpa .. "/matcha-icefall-zh-baker" },
            models = { "model-steps-3.onnx" },
            vocoders = { root .. "/vocos-22khz-univ.onnx", sherpa .. "/vocos-22khz-univ.onnx",
                "/data/models/vocos-22khz-univ.onnx" },
        },
        ["zh-kokoro"] = {
            kind = "kokoro", label = "中文女声·Kokoro 多语（自然）", langs = "zh", sid = 3,
            dirs = kokoro, models = { "model.onnx", "kokoro-v1.0.fp16.onnx" },
        },
        ["en-kokoro"] = {
            kind = "kokoro", label = "英文女声·Kokoro（自然）", langs = "en", sid = 0,
            dirs = kokoro, models = { "model.onnx", "kokoro-v1.0.fp16.onnx" },
        },
    }
end

local SHERPA_ORDER = { "zh-baker", "zh-kokoro", "en-kokoro" }

local function has_cjk(s) return (s:find("[\228-\233][\128-\191]") ~= nil) end

-- 候选目录里第一个真有模型文件的 → 目录, 模型文件名；全都没有返回 nil
local function voice_dir(v)
    for _, d in ipairs(v.dirs or {}) do
        d = strip(d)
        for _, m in ipairs(v.models or {}) do
            if exists(d .. "/" .. m) then return d, m end
        end
    end
    return nil
end

local function first_file(list)
    for _, p in ipairs(list) do
        if exists(strip(p)) then return strip(p) end
    end
    return nil
end

-- 默认声音：**能用的才算默认**。老逻辑写死 zh-baker，本机没这模型就直接失败，
-- 明明同一个二进制 + kokoro 模型就能出声。
local function pick_default(sv, text)
    local want = has_cjk(text)
        and { "zh-baker", "zh-kokoro" }
        or { "en_US-lessac-medium", "en-kokoro" }
    for _, name in ipairs(want) do
        local v = sv[name]
        if v then
            if voice_dir(v) then return name end
        elseif exists(piper_models() .. "/" .. name .. ".onnx") then
            return name
        end
    end
    return want[1]
end

local function list_voices()
    local lines = {}
    local pdir = piper_models()
    local p = io.popen("ls -1 " .. shq(pdir) .. "/*.onnx 2>/dev/null")
    if p then
        for line in p:lines() do
            local n = line:match("([^/]+)%.onnx$")
            if n then
                local ok = exists(line .. ".json")
                lines[#lines + 1] = string.format("  %-22s piper  %s", n, ok and "" or "（缺 .json）")
            end
        end
        p:close()
    end
    local sv = sherpa_voices()
    for _, name in ipairs(SHERPA_ORDER) do
        local v = sv[name]
        local dir = voice_dir(v)
        lines[#lines + 1] = string.format("  %-22s %-6s %s%s", name, v.kind, v.label,
            dir and "" or ("（模型缺失：找过 " .. table.concat(v.dirs, " / ") .. "）"))
    end
    return "可用声音（piper: " .. pdir .. "，sherpa: " .. sherpa_bin() .. "）：\n"
        .. table.concat(lines, "\n")
        .. "\n不给 voice 时按文本自动选**真能用的**：中文 zh-baker → zh-kokoro，英文 en_US-lessac-medium → en-kokoro"
end

-- 不能假设 44 字节标准头：piper/ffmpeg 产出的 wav 常带 LIST/INFO 块，
-- 按固定偏移读 data 长度会读成 LIST 的块长（实测 seconds 被算成 0.00，rtf 变成 4 位数）。
-- 这里正经走一遍 chunk 链：fmt 里取 byteRate，data 里取长度（为 0 时退回文件大小）。
local function wav_seconds(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local hdr = f:read(4096) or ""
    local fsz = f:seek("end") or 0
    f:close()
    local n = #hdr
    local function u32(off) -- off 为 0 基偏移
        local a, b, c, d = hdr:byte(off + 1, off + 4)
        if not a then return 0 end
        return a + b * 256 + c * 65536 + d * 16777216
    end
    if n < 12 or hdr:sub(1, 4) ~= "RIFF" or hdr:sub(9, 12) ~= "WAVE" then
        if fsz > 0 then return 0 end
        return 0
    end
    local pos, br, ds = 12, 0, 0
    while pos + 8 <= n do
        local id  = hdr:sub(pos + 1, pos + 4)
        local csz = u32(pos + 4)
        if id == "fmt " then
            br = u32(pos + 16)                      -- byteRate = 每帧字节 × 采样率
        elseif id == "data" then
            ds = csz
            if ds == 0 or ds == 4294967295 then     -- 流式写头，长度回填不了
                ds = fsz - (pos + 8)
            end
            break
        end
        pos = pos + 8 + csz + (csz % 2)             -- 块按偶数字节对齐
        if csz < 0 then break end
    end
    if br > 0 and ds > 0 then return ds / br end
    return 0
end

-- 响度归一化。**不要用峰值归一化**：实测 zh-baker 输出峰值顶到 0.0 dBFS 时，
-- 积分响度仍只有 -17.1 LUFS（人耳听感=偏小），因为峰值归一化管不住均值。
-- 这里走 EBU R128 loudnorm，默认目标 -12 LUFS（手机播语音的水平），TP -1 dBTP，
-- 单遍动态模式（够快）。LITE_TTS_LUFS 改目标，LITE_TTS_GAIN=0 整个关掉。
local function wav_rate(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local hdr = f:read(44) or ""
    f:close()
    local a, b, c, d = hdr:byte(25, 28)
    if not a then return nil end
    local r = a + b * 256 + c * 65536 + d * 16777216
    if r >= 8000 and r <= 192000 then return r end
    return nil
end

local function normalize(out)
    if os.getenv("LITE_TTS_GAIN") == "0" then return end
    -- 关掉 alimiter 的 level 自动增益（默认 level=true 会把峰值顶到 +2 dB 削顶）
    local af = os.getenv("LITE_TTS_AF")
    if not af or af == "" then
        af = "acompressor=threshold=-18dB:ratio=3:attack=5:release=150:makeup=3,"
            .. "alimiter=limit=0.94:level=disabled"
    end
    local rate = wav_rate(out) or 22050
    local tmp = out .. ".norm.wav"
    local cmd = string.format(
        "ffmpeg -hide_banner -nostdin -y -i %s -af %s -ar %d %s >/dev/null 2>&1",
        shq(out), shq(af), rate, shq(tmp))
    run(cmd)
    local f = io.open(tmp, "rb")
    if f then
        f:close()
        os.remove(out)
        os.rename(tmp, out)
    end
end

-- 放音设备：别写死 plughw:2,0。卡号是「这台机器上插了什么」的函数：
--   本机 = card 1 (NICEHCK NK1 MAX, USB)，123 = card 3 (LC2100, USB)，都挂 USB，
--   但中间隔着 H616 Codec / NVidia HDMI / ALC892，序号天然不同。写死 2 的后果是
--   本机落到 ALC892 板载、123 上那张卡根本不存在 → 只有 aplay 默认设备兜底在撑，
--   听起来"能用"其实是在往系统默认（HDMI）丢声音。
-- 顺序：args.device/LITE_TTS_DEV 显式给 → 第一个带 USB 的声卡 → nil（交给 aplay 默认）。
local function usb_play_dev()
    local p = io.popen("aplay -l 2>/dev/null", "r")
    if not p then return nil end
    local txt = p:read("*a") or ""
    p:close()
    for line in txt:gmatch("[^\n]+") do
        if line:find("^card%s+%d+:") and line:lower():find("usb") then
            local c = tonumber(line:match("^card%s+(%d+):"))
            local d = tonumber(line:match("device%s+(%d+):")) or 0
            if c then return c, d end
        end
    end
    return nil
end

-- 返回 dev（可为 nil）、card（amixer 用，可为 nil）
local function pick_dev(args)
    local explicit = args.device or os.getenv("LITE_TTS_DEV")
    if explicit and explicit ~= "" then
        local c = tonumber(explicit:match("plughw:(%d+),") or explicit:match("hw:(%d+),")
            or explicit:match("^plughw:(%d+)$") or explicit:match("^hw:(%d+)$"))
        return explicit, tonumber(args.card) or c
    end
    local c, d = usb_play_dev()
    if c then return string.format("plughw:%d,%d", c, d), tonumber(args.card) or c end
    return nil, tonumber(args.card)
end

local function play_file(args, out)
    local played, play_err = false, nil
    local function try_play(dev)
        local cmd = string.format("aplay -q %s %s; echo \"rc=$?\"", dev and ("-D " .. shq(dev)) or "", shq(out))
        local log = run(cmd) or ""
        if log:find("rc=0") then return true end
        play_err = log:gsub("%s+$", "")
        return false
    end
    local dev, card = pick_dev(args)
    -- volume 只对这一次放音生效：先记住当前值，放完立刻恢复。
    -- 以前是直接 sset 永久改混音器，一次 volume=50 就把整机按到 32/63(-31dB) 再也不回升，
    -- 后面每次提示音都小声，只能靠人发现。现在必须自恢复。
    local vol = tonumber(args.volume)
    local saved
    -- card 可能为 nil（机器上没有 USB 声卡，dev 也退成 aplay 默认）：
    -- 这时不能猜卡号去 amixer -c 0，否则会去动板载 HDMI 的混音器。
    if vol and card then
        vol = math.max(0, math.min(100, vol))
        local st = run(string.format("amixer -c %d sget 'PCM' 2>/dev/null", card)) or ""
        saved = st:match("Playback%s+(%d+)%s+%[")
        run(string.format("amixer -c %d sset 'PCM' %d%% >/dev/null 2>&1", card, math.floor(vol)))
    end
    -- 自听门：播放期间语音循环必须闭嘴，否则它会把喇叭里的 TTS 当用户说话再转写一遍
    -- （实测天气播报被听成"拼门工业公里每小时"直接当指令执行）。标记带过期时间，进程被杀也会自动失效。
    -- 软件衰减：硬件混音器保持用户确认的 47/63 不动，只在放音时把波形压小。
    -- LITE_TTS_GAIN=1 关闭衰减；0.5 ≈ 低 6dB，主观上小一截。
    local gain = tonumber(os.getenv("LITE_TTS_GAIN") or "0.5") or 0.5
    local src = out
    if gain > 0 and gain < 1 then
        local soft = out:gsub("%.wav$", "") .. "-soft.wav"
        local ff = os.getenv("LITE_FFMPEG") or "/usr/bin/ffmpeg"
        local rc = run(string.format("%s -hide_banner -loglevel error -y -i %s -af volume=%.2f %s >/dev/null 2>&1; echo rc=$?",
            shq(ff), shq(out), gain, shq(soft)))
        if (rc or ""):find("rc=0") and io.open(soft, "r") then src = soft end
    end
    local BUSY = (strip(os.getenv("TMPDIR") or "/tmp")) .. "/lite-tts-busy"
    run(string.format("printf %s > %s", shq(tostring(os.time() + 600)), shq(BUSY)))
    local keep, keep_src = out, src
    out = src
    played = try_play(dev) or try_play(nil)
    out = keep
    if keep_src ~= keep then run(string.format("rm -f %s", shq(keep_src))) end
    -- 留 0.6s 让尾音/混响散掉再放开麦克风
    run(string.format("sleep 0.6; rm -f %s", shq(BUSY)))
    if saved then
        run(string.format("amixer -c %d sset 'PCM' %s >/dev/null 2>&1", card, saved))
    end
    return played, play_err
end

local function out_path(args)
    local tmpdir = strip(os.getenv("TMPDIR") or "/tmp")
    local out = args.out
    if not out or out == "" then out = string.format("%s/lite-tts-%d.wav", tmpdir, os.time()) end
    return out
end

-- piper：中文 huayan / 英文 lessac
local function synth_piper(args, voice)
    local root = piper_root()
    local bin = root .. "/piper"
    if not exists(bin) then
        return nil, "找不到 piper（" .. bin .. "）— 解开 piper_linux_aarch64.tar.gz 到该目录，或设 LITE_PIPER_ROOT"
    end
    local espeak = root .. "/espeak-ng-data"
    if not exists(espeak) then return nil, "缺少 espeak-ng-data：" .. espeak end
    local model = piper_models() .. "/" .. voice .. ".onnx"
    if not exists(model) then
        return nil, "模型缺失 " .. model .. " — action=list 看现有声音，或换 voice"
    end
    local out = out_path(args)
    -- 文本走临时文件，不用 printf | piper：管道会把 stdin 让给管道，
    -- 而 run() 的 < /dev/null 保护会把它顶掉（见 run() 注释）。
    local tin = os.tmpname()
    local itf = io.open(tin, "wb")
    if not itf then return nil, "无法写临时文件 " .. tin end
    itf:write(args.text)
    itf:close()
    local cmd = string.format(
        "cd %s && LD_LIBRARY_PATH=%s ./piper -m %s -f %s --espeak_data %s -q < %s",
        shq(root), shq(root), shq(model), shq(out), shq(espeak), shq(tin))
    local speed = tonumber(args.speed)
    if speed and speed > 0 and speed ~= 1 then
        cmd = cmd .. " --length_scale " .. string.format("%.3f", 1 / speed)
    end
    if args.noise then cmd = cmd .. " --noise_scale " .. string.format("%.3f", args.noise) end
    if args.speaker then cmd = cmd .. " -s " .. string.format("%d", args.speaker) end
    local t0 = os.time()
    local log, err = run(cmd, true)
    os.remove(tin)
    local dt = os.time() - t0
    if not exists(out) then
        return nil, "合成失败 " .. tostring(err or "") .. "\n" .. tostring(log or ""):sub(-300)
    end
    return out, nil, dt, "piper"
end

-- Matcha(zh-baker) 的前端靠 lexicon.txt 逐字查表，表里没有阿拉伯数字/ASCII 字母：
-- 纯数字整句直接 "generate failed"，混在中文里则被静默吞掉（"下午3点" → 只剩"下午点"，
-- "3.5" → 0.08s 静音）。所以在送进 ttsd 之前把数字读成汉字：
--   ≤4 位按位值（3点→三点、11月→十一月、1500→一千五百），
--   ≥5 位逐位（2026年→二零二六年，也覆盖手机号/证件号），小数逐位（3.5→三点五）。
-- 只对 matcha 生效（VITS/MeloTTS 自带正规化，不动它）。
local CN = { "零", "一", "二", "三", "四", "五", "六", "七", "八", "九" }
local UNIT = { "", "十", "百", "千" }

local function zh_some4(s)                  -- 1..4 位、无前导零 → 按位值读
    local out, zero, n = {}, false, #s
    for i = 1, n do
        local d = tonumber(s:sub(i, i))
        if d == 0 then
            zero = true
        else
            if zero and #out > 0 then out[#out + 1] = "零" end
            zero = false
            out[#out + 1] = CN[d + 1] .. UNIT[n - i + 1]
        end
    end
    local r = table.concat(out)
    if r:sub(1, 6) == "一十" then r = "十" .. r:sub(7) end   -- 一十一 → 十一、一十 → 十
    return r
end

local function zh_each(s)                   -- 逐位读
    local out = {}
    for i = 1, #s do out[#out + 1] = CN[tonumber(s:sub(i, i)) + 1] end
    return table.concat(out)
end

local function zh_num(s)
    if s:match("^0+$") then return ("零"):rep(#s) end
    s = s:gsub("^0+", "")
    if #s > 8 then return zh_each(s) end      -- 手机号/证件号：逐位
    if #s <= 4 then return zh_some4(s) end
    local hi, lo = s:sub(1, #s - 4), s:sub(#s - 3)   -- 5..8 位：万
    local r = zh_some4(hi) .. "万"
    if tonumber(lo) == 0 then return r end
    if lo:sub(1, 1) == "0" then r = r .. "零" end
    return r .. zh_some4(lo:gsub("^0+", ""))
end

local function zh_digits(s)
    if type(s) ~= "string" or not s:find("%d") then return s end
    s = s:gsub("(%d+)年", function(a) return zh_each(a) .. "年" end)   -- 年份逐位：2026年 → 二零二六年
    s = s:gsub("(%d+)%.(%d+)", function(a, b) return zh_num(a) .. "点" .. zh_each(b) end)
    return (s:gsub("%d+", zh_num))
end

-- sherpa-onnx：Matcha（快）/ VITS MeloTTS（自然但慢）
-- 常驻 TTS 服务：模型已加载，单句只需推理（A53 上 18s -> ~1s）。
-- 失败（服务没起/协议不符）一律返回 nil,err，由调用方回退到原二进制。
local function synth_daemon(args, v, out)
    local sock = strip(os.getenv("LITE_TTSD_SOCK") or "/run/ttsd.sock")
    if os.getenv("LITE_TTSD") == "0" then return nil, "disabled" end
    -- 客户端脚本随仓库走（helper/ttssrc/ttscli.py）：源码树和安装版都靠 HELPER 定位，
    -- LITE_TTSCLI 可覆盖。找不到就当没有 daemon，回退原二进制。
    local cli = os.getenv("LITE_TTSCLI")
    if not cli or cli == "" then
        cli = helper_file("ttssrc/ttscli.py")
        if not exists(cli) then cli = home() .. "/helper/ttssrc/ttscli.py" end
    end
    if not exists(cli) then return nil, "no client" end
    local speed = tonumber(args.speed) or 1.0
    local cmd = string.format("python3 %s %s %s %s %s",
        shq(cli), shq(sock),
        shq(args.text), string.format("%.3f", speed), shq(out))
    local t0 = os.time()
    local log = run(cmd)
    if not exists(out) then return nil, tostring(log or ""):sub(-300) end
    return out, nil, os.time() - t0, v.kind
end

local function synth_sherpa(args, name, v)
    local bin = sherpa_bin()
    if v.kind == "matcha" then
        local t = zh_digits(args.text)              -- 数字读成汉字，见 zh_digits 注释
        if t ~= args.text then
            local a = {}
            for k, x in pairs(args) do a[k] = x end
            a.text = t
            args = a
        end
        local o, err, dt = synth_daemon(args, v, out_path(args))
        if o then return o, nil, dt, v.kind end
    end
    if not exists(bin) then
        return nil, "找不到 " .. bin .. " — 或设 LITE_SHERPA_BIN 指向 sherpa-onnx-offline-tts 所在目录/完整路径"
    end
    local dir, mfile = voice_dir(v)
    if not dir then
        return nil, "模型缺失 " .. name .. "（找过 " .. table.concat(v.dirs, " / ") .. "）"
    end
    local model = dir .. "/" .. mfile
    local out = out_path(args)
    local threads = tonumber(args.threads) or 4
    local speed = tonumber(args.speed)
    local parts = {
        shq(bin),
        string.format("--%s-length-scale=%s", v.kind, string.format("%.3f", (speed and speed > 0) and (1 / speed) or 1)),
        "--num-threads=" .. string.format("%d", threads),
        "--output-filename=" .. shq(out),
    }
    if v.kind == "matcha" then
        local vocoder = first_file(v.vocoders)
        if not vocoder then return nil, "vocoder 缺失（找过 " .. table.concat(v.vocoders, " / ") .. "）" end
        parts[#parts + 1] = "--matcha-acoustic-model=" .. shq(model)
        parts[#parts + 1] = "--matcha-vocoder=" .. shq(vocoder)
        parts[#parts + 1] = "--matcha-tokens=" .. shq(dir .. "/tokens.txt")
        parts[#parts + 1] = "--matcha-lexicon=" .. shq(dir .. "/lexicon.txt")
    elseif v.kind == "kokoro" then
        -- Kokoro 多语模型的参数形态（实测本机 1.3(加载)+4s）：
        --   tokens=tokens.txt, voices=voices.bin|voices-v1.0.bin,
        --   data-dir=espeak-ng-data（缺了报 "Please provide --kokoro-data-dir"）,
        --   lexicon 只给真有的那几个文件（中文靠 lexicon-zh.txt）
        local voices = first_file({ dir .. "/voices.bin", dir .. "/voices-v1.0.bin" })
        if not voices then return nil, "Kokoro voices.bin 缺失（" .. dir .. "）" end
        local lex = {}
        for _, f in ipairs({ "lexicon-us-en.txt", "lexicon-zh.txt" }) do
            if exists(dir .. "/" .. f) then lex[#lex + 1] = dir .. "/" .. f end
        end
        parts[#parts + 1] = "--kokoro-model=" .. shq(model)
        parts[#parts + 1] = "--kokoro-tokens=" .. shq(dir .. "/tokens.txt")
        parts[#parts + 1] = "--kokoro-voices=" .. shq(voices)
        parts[#parts + 1] = "--kokoro-data-dir=" .. shq(dir .. "/espeak-ng-data")
        if #lex > 0 then parts[#parts + 1] = "--kokoro-lexicon=" .. shq(table.concat(lex, ",")) end
        parts[#parts + 1] = "--sid=" .. string.format("%d",
            math.max(0, math.floor(tonumber(args.speaker) or v.sid or 0)))
    else
        parts[#parts + 1] = "--vits-model=" .. shq(model)
        parts[#parts + 1] = "--vits-tokens=" .. shq(dir .. "/tokens.txt")
        parts[#parts + 1] = "--vits-lexicon=" .. shq(dir .. "/lexicon.txt")
        if args.speaker then
            parts[#parts + 1] = "--sid=" .. string.format("%d", args.speaker)
        end
        if args.noise then
            parts[#parts + 1] = "--vits-noise-scale=" .. string.format("%.3f", args.noise)
        end
    end
    parts[#parts + 1] = shq(args.text)
    local t0 = os.time()
    local log, err = run(table.concat(parts, " "))
    local dt = os.time() - t0
    if not exists(out) then
        return nil, "合成失败 " .. tostring(err or "") .. "\n" .. tostring(log or ""):sub(-400)
    end
    return out, nil, dt, v.kind
end

local function synth(args)
    local text = args.text
    local sv = sherpa_voices()
    local voice = args.voice
    if not voice or voice == "" then
        voice = os.getenv("LITE_TTS_VOICE")
    end
    if not voice or voice == "" then
        voice = pick_default(sv, text)
    end

    local out, err, dt, engine
    if sv[voice] then
        out, err, dt, engine = synth_sherpa(args, voice, sv[voice])
    elseif voice == "auto" then
        voice = pick_default(sv, text)
        if sv[voice] then
            out, err, dt, engine = synth_sherpa(args, voice, sv[voice])
        else
            out, err, dt, engine = synth_piper(args, voice)
        end
    else
        out, err, dt, engine = synth_piper(args, voice)
    end
    if not out then return nil, err end

    normalize(out)
    local sec = wav_seconds(out)
    local played, play_err = false, nil
    if args.play ~= false then played, play_err = play_file(args, out) end

    local res = string.format(
        '{"ok":true,"wav":"%s","voice":"%s","engine":"%s","chars":%d,"seconds":%.2f,"elapsed":%d,"played":%s,"rtf":%.2f}',
        json_esc(out), json_esc(voice), tostring(engine), #text, sec, dt or 0, tostring(played),
        (sec > 0 and dt and dt > 0) and (dt / sec) or 0)
    if not played and args.play ~= false and play_err and play_err ~= "" then
        res = res:gsub("}$", ',"play_error":"' .. json_esc(play_err) .. '"}')
    end
    return res
end

local SCHEMA = {
    name = "tts",
    description = "文本转语音，完全本机（piper / sherpa-onnx，CPU），无网络。"
        .. "含中文默认用 zh-baker（Matcha 3步，自然且接近实时）；纯英文默认 en_US-lessac-medium。"
        .. "voice=zh_CN-huayan-medium 为中文 piper 老声音（最快）。"
        .. "speed 调语速，play=false 只出 wav 不放音。",
    parameters = {
        type = "object",
        properties = {
            action = { type = "string", enum = { "speak", "list" }, description = "speak（默认）=合成，list=列可用声音" },
            text = { type = "string", description = "要合成的文本（中文/英文，按句读自动切分）" },
            out = { type = "string", description = "wav 输出路径，默认 /tmp/lite-tts-<时间>.wav" },
            play = { type = "boolean", description = "合完直接放音，默认 true" },
            device = { type = "string", description = "放音设备，默认 plughw:2,0（USB 声卡），非 play 时忽略" },
            voice = { type = "string", description = "声音名：zh-baker（默认中文）/ en_US-lessac-medium（默认英文）/ zh_CN-huayan-medium；见 action=list" },
            speed = { type = "number", description = "语速倍率，>1 更快，默认 1.0" },
            threads = { type = "integer", description = "sherpa 推理线程数，默认 4" },
            volume = { type = "number", description = "放音音量百分比 0-100；省略=不改系统音量" },
            card = { type = "integer", description = "混音器卡号，默认 2（USB LC2100）" },
            speaker = { type = "number", description = "多说话人模型的声音 id，默认 0" },
            noise = { type = "number", description = "noise_scale（piper 默认 0.667 / vits 默认 0.667）" },
        },
        required = { "text" },
    },
}

-- 本文件是 helper/lib/ 里的共享实现（不是插件，不进工具清单），
-- 插件入口统一在 helper/voice.lua。
local function run_tts(args)
    args = args or {}
    if args.action == "list" then return list_voices() end
    local text = args.text
    if not text or text == "" then
        return "tts: 缺少 text（要合成的文字）；action=list 可看可用声音"
    end
    local ok, res, err = pcall(synth, args)
    if not ok then return "tts 失败: " .. tostring(res) end
    if not res then return "tts 失败: " .. tostring(err) end
    return res
end

return { SCHEMA = SCHEMA, run = run_tts, list = list_voices }
