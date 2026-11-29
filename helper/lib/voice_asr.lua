-- helper/lib/voice_asr.lua — 语音转文字，完全本机（whisper.cpp / CPU），无任何网络调用
--   LITE_ASR_CTX       覆盖自动 audio-ctx（帧，10ms/帧）
--   LITE_WHISPER_QUANT 量化后缀，默认 q5_1（off/f16 = 全精度）
--   LITE_ASR_BACKEND   固定 local，无其他取值
-- 本机：whisper.cpp（CPU）
--   LITE_WHISPER_BIN   默认按候选探测（~/src/whisper.cpp/build/bin、$LITE_HOME/bin、/opt/…）
--   LITE_WHISPER_MODEL 目录，默认按候选探测（~/models/whisper、/data/models/whisper）
-- SenseVoice.cpp CLI（本机有 /opt/SenseVoice.cpp，123 只有常驻 asrd）：
--   SENSEVOICE_BIN / SENSEVOICE_MODEL 不设就按候选探测
local function home() return os.getenv("HOME") or "/root" end

local function exists(p)
    local f = io.open(p, "rb")
    if f then f:close(); return true end
    return false
end

-- 多路径候选：环境变量优先（设了就照用，不存在也照用，报错才指得到用户设的路径），
-- 其余按顺序取第一个存在的。本机(/opt + /data/models)与 123($LITE_HOME + ~/models)
-- 共用这份代码，不用谁去 export 一堆变量。
local function pick(list)
    for _, p in ipairs(list) do
        if exists(p) then return p end
    end
    return list[1]
end

local function lite_home() return home() .. "/.local/share/lite" end

local function bin_path()
    local b = os.getenv("LITE_WHISPER_BIN")
    if b and b ~= "" then return b end
    return pick({
        lite_home() .. "/bin/whisper-cli",
        home() .. "/src/whisper.cpp/build/bin/whisper-cli",
        "/opt/whisper.cpp/build/bin/whisper-cli",
        "/usr/local/bin/whisper-cli",
    })
end

local function model_dir()
    local d = os.getenv("LITE_WHISPER_MODEL")
    if d and d ~= "" then return (d:gsub("/+$", "")) end
    return pick({
        home() .. "/models/whisper",
        lite_home() .. "/models/whisper",
        "/data/models/whisper",
    })
end

-- ---------- SenseVoice.cpp CLI（本机有，123 靠 asrd 常驻） ----------
local function sv_bin()
    local b = os.getenv("SENSEVOICE_BIN")
    if b and b ~= "" then return b end
    return pick({
        "/opt/SenseVoice.cpp/bin/sense-voice-main",
        lite_home() .. "/bin/sense-voice-main",
        "/usr/local/bin/sense-voice-main",
    })
end

local function sv_model()
    local m = os.getenv("SENSEVOICE_MODEL")
    if m and m ~= "" then return m end
    return pick({
        "/data/models/sense-voice-small-q4_k.gguf",
        home() .. "/models/sensevoice/sense-voice-small-q4_k.gguf",
        home() .. "/models/sensevoice/sense-voice-small.gguf",
    })
end

-- sense-voice-main 的输出是 "[0.09-0.64] 文本" 每行一段，yue/en/zh 会带 <|zh|> 这类标签；
-- 与 core/voice.lua:clean 同一套判据，这里只留够用的最小版。
local function sv_clean(s)
    local out = {}
    for line in (s or ""):gmatch("[^\r\n]+") do
        line = line:gsub("%[%d+%.%d+%-%d+%.%d+%]", " ")
        line = line:gsub("<|[^>]-|>", " ")
        line = line:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and not line:match("^[%p%s]+$") and line ~= "main:" then
            out[#out + 1] = line
        end
    end
    return table.concat(out, " ")
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function run(cmd)
    local p = io.popen(cmd .. " 2>&1", "r")
    if not p then return nil, "popen failed" end
    local out = p:read("*a") or ""
    local ok, how, code = p:close()
    return out, ok and nil or ("exit " .. tostring(code or how))
end

local function slurp(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local SCHEMA = {
    name = "asr",
    description = "语音转文字，完全本机、无任何网络调用。三条后端按可用性自动挑：asrd 常驻（SenseVoice，1-2s、中文更准）"
        .. " → SenseVoice.cpp CLI（本机 /opt，3s 音频约 0.7s） → whisper.cpp（CPU，8-10s）；lang=zh/en/auto。",
    parameters = {
        type = "object",
        properties = {
            path = { type = "string", description = "音频文件路径（wav/mp3/m4a/ogg，任意 ffmpeg/av 能解格式）" },
            backend = { type = "string", enum = { "auto", "daemon", "sensevoice", "local" },
                description = "auto=按可用性挑（asrd → SenseVoice CLI → whisper）；daemon/sensevoice/local 强制其一" },
            model = { type = "string", enum = { "tiny", "base", "small", "medium" }, description = "仅本机用，默认 base" },
            lang = { type = "string", description = "语言代码 zh/en/ja…，默认 auto" },
            threads = { type = "number", description = "仅本机用：线程数，默认 4" },
            prompt = { type = "string", description = "仅本机用：初始 prompt（中文默认给简体提示，抑制繁体输出）" },
        },
        required = { "path" },
    },
}

-- ---------- 转码（两个后端共用） ----------
-- whisper.cpp 只吃 16k 单声道 wav；asrd 走 SherpaOnnxReadWave 也吃 wav，所以一次转好两边都能用。
local function to_wav(path, tag)
    local wav = tag .. ".wav"
    run(string.format(
        "ffmpeg -nostdin -loglevel error -y -i %s -ar 16000 -ac 1 -c:a pcm_s16le %s",
        shq(path), shq(wav)))
    if not exists(wav) then return nil, "ffmpeg 转 wav 失败（只认 ffmpeg 能解的格式）" end
    return wav
end

local function asrctl_path()
    local p = os.getenv("ASRCTL")
    if p and p ~= "" then return p end
    local d = os.getenv("LITE_HOME")
    if not d or d == "" then d = home() .. "/.local/share/lite" end
    return d .. "/bin/asrctl"
end

-- ---------- asrd 常驻（优先） ----------
-- 盒子上 SenseVoice 常驻认中文比 whisper 准（whisper 在 A53 上慢且爱出繁体/重复），
-- 协议见 helper/asrsrc/asrd.c:29：一行 "SA <wav 路径>" → {"ok":1,"text":…}。
-- 用 asrctl 而非进程内 FFI：arm64fix.md §3 记过 connect() 的 cdef 在 lite 进程里被
-- core/net.lua 的 sockaddr_in* 原型占住，asrctl 是现成客户端（rpath $ORIGIN 随包发）。
local function daemon_transcribe(wav)
    local ctl = asrctl_path()
    if not exists(ctl) then return nil, "找不到 asrctl（" .. ctl .. "）" end
    local sock = os.getenv("ASR_SOCK")
    if not sock or sock == "" then sock = "/run/asrd.sock" end
    -- 注意：裸路径走**离线** SenseVoice；"SA <path>" 是流式通道的追加帧，会累加到上一条
    -- 结果上（连发三次文本越滚越长），一次性识别绝不能用 SA。
    local out = run(string.format("ASR_SOCK=%s %s %s", shq(sock), shq(ctl), shq(wav)))
    out = (out or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local text = out:match('"text"%s*:%s*"(.-)"%s*[,}]')
    if text then
        -- asrd 回的是 JSON 转义串：只可能带 \" \\ \n，够用
        text = text:gsub('\\"', '"'):gsub("\\n", " "):gsub("\\\\", "\\")
        if text ~= "" then return text, "[asrd/SenseVoice]" end
        return nil, "asrd 识别为空"
    end
    return nil, "asrd 无响应（" .. out:sub(1, 120) .. "）"
end

-- ---------- 本机 ----------
local function local_transcribe(args, wav, tag)
    local bin = bin_path()
    if not exists(bin) then
        return nil, "找不到 whisper-cli（" .. bin .. "）— 先编译 ~/src/whisper.cpp，或设 LITE_WHISPER_BIN"
    end
    local name = args.model or os.getenv("LITE_WHISPER_DEFAULT") or "base"
    -- A53 是内存带宽瓶颈，q5_1 比 f16 快 1.5-2x 且质量几乎无损，故量化优先
    local quant = args.quant or os.getenv("LITE_WHISPER_QUANT")
    if quant == nil then quant = "q5_1" end
    if quant == "off" or quant == "f16" or quant == "none" then quant = "" end
    local dir = model_dir()
    local model
    if quant ~= "" then
        local qm = dir .. "/ggml-" .. name .. "-" .. quant .. ".bin"
        if exists(qm) then model = qm end
    end
    if not model then
        local fm = dir .. "/ggml-" .. name .. ".bin"
        if exists(fm) then
            model = fm
        else
            local alt = dir .. "/ggml-base.bin"
            if exists(alt) then model = alt
            else return nil, "模型缺失 " .. fm .. " — 下 ggml-" .. name .. ".bin 放进 " .. dir end
        end
    end
    local out = tag .. ".out"

    local cmd = string.format(
        "%s -m %s -f %s -t %d -otxt -of %s -np",
        shq(bin), shq(model), shq(wav), math.max(1, math.min(4, args.threads or 4)), shq(out))
    -- whisper 默认 30s 编码窗口：短指令 90% 算力白费。按 wav 字节数推时长自动收窄
    local ac = tonumber(args.ac) or tonumber(os.getenv("LITE_ASR_CTX") or "")
    if not ac then
        local sz = 0
        local f = io.open(wav, "rb")
        if f then sz = f:seek("end") or 0; f:close() end
        local sec = math.max(0, (sz - 44)) / 32000   -- 16k*2ch? => 16k mono s16 = 32000 B/s
        ac = math.ceil((sec * 100 + 128) / 128) * 128
        if ac < 256 then ac = 256 end
        if ac > 1500 then ac = 1500 end
    end
    cmd = cmd .. " -ac " .. string.format("%d", ac)
    if args.lang and args.lang ~= "" and args.lang ~= "auto" then
        cmd = cmd .. " -l " .. shq(args.lang)
    end
    -- 中文默认给个简体初始 prompt：whisper 没它常输出繁体
    local prompt = args.prompt or os.getenv("LITE_ASR_PROMPT")
    if not prompt and (args.lang == "zh" or args.lang == "cmn") then
        prompt = "以下是普通话的句子，使用简体中文。常用词：项目评审、材料、邮箱、会议、日程、待办、通知。"
    end
    if prompt and prompt ~= "" then cmd = cmd .. " --prompt " .. shq(prompt) end
    local log, err = run(cmd)
    local text = slurp(out .. ".txt")
    os.remove(wav)
    os.remove(out .. ".txt")
    if text then
        text = text:gsub("^%s+", ""):gsub("%s+$", "")
        if text ~= "" then return text, "[local/whisper.cpp " .. name .. "]" end
    end
    local tail = (log or ""):sub(-300)
    return nil, "本机识别为空 " .. tostring(err or "") .. (tail ~= "" and ("\n" .. tail) or "")
end

-- ---------- 本机 SenseVoice CLI（3 秒音频 0.7s，比 whisper 快一个量级） ----------
-- 只在没有 asrd 常驻时用；参数形态见 core/voice.lua:asr_cmd(-ng = 纯 CPU)。
local function sv_transcribe(args, wav)
    local bin, model = sv_bin(), sv_model()
    if not exists(bin) then return nil, "找不到 sense-voice-main（" .. bin .. "）" end
    if not exists(model) then return nil, "找不到 SenseVoice 模型（" .. model .. "）" end
    local lang = args.lang
    if not lang or lang == "" then lang = os.getenv("SENSEVOICE_LANG") or "auto" end
    local th = math.max(1, math.min(8, tonumber(args.threads) or 4))
    -- sense-voice-main 会把 fbank_lfr_cmvn_feature.json 落在 cwd：先进 wav 所在的临时目录再跑，
    -- 否则仓库/任意 cwd 里凭空多一个 46KB 未跟踪文件
    local dir = (wav:match("^(.*)/[^/]*$") or ".")
    -- stderr 全是模型加载日志（几十行），落文件；不用 run()：它在命令末尾追加 2>&1，会把日志并回 stdout
    local errlog = dir .. "/sv.err.log"
    local p = io.popen(string.format("cd %s && %s -m %s -f %s -l %s -t %d -ng 2>%s",
        shq(dir), shq(bin), shq(model), shq(wav), shq(lang), th, shq(errlog)), "r")
    if not p then return nil, "popen failed" end
    local out = p:read("*a") or ""
    local ok, how, code = p:close()
    local text = sv_clean(out)
    if text ~= "" then return text, "[SenseVoice.cpp]" end
    return nil, "SenseVoice 识别为空 " .. (ok and "" or ("exit " .. tostring(code or how)))
        .. "\n" .. tostring(out):sub(-300)
end

local function transcribe(args)
    local path = args.path
    if not path or path == "" then return "asr: 缺少 path" end
    if not exists(path) then return "asr: 文件不存在 " .. path end
    local tmpdir = os.getenv("TMPDIR") or "/tmp"
    local tag = string.format("%s/lite-asr-%d", tmpdir:gsub("/+$", ""), os.time())
    local wav, werr = to_wav(path, tag)
    if not wav then return werr end
    local want = args.backend or os.getenv("LITE_ASR_BACKEND") or "auto"
    local derr
    if want ~= "local" then
        local text, how = daemon_transcribe(wav)
        if text then
            os.remove(wav)
            return text, how
        end
        derr = how
        if want == "daemon" then
            os.remove(wav)
            return "asr: asrd 不可用 — " .. tostring(derr)
        end
    end
    -- 没有常驻就先试 SenseVoice CLI（本机：/opt/SenseVoice.cpp），最后才 whisper
    local svtry = (want ~= "local")
    local sv_how
    if svtry then
        local t, h = sv_transcribe(args, wav)
        if t then
            os.remove(wav)
            return t, h
        end
        sv_how = h
    end
    -- 语言给了 zh/en 等显式值时 whisper 才有意义；纯 auto 且 SenseVoice 已在，就不再兜底
    local text, how = local_transcribe(args, wav, tag)
    if text then return text, how end
    return nil, tostring(how)
        .. (sv_how and ("；SenseVoice: " .. tostring(sv_how)) or "")
        .. (derr and ("；asrd: " .. tostring(derr)) or "")
end

-- 本文件是 helper/lib/ 里的共享实现（不是插件），插件入口统一在 helper/voice.lua。
local function run_asr(args)
    args = args or {}
    local ok, res, how = pcall(transcribe, args)
    if not ok then return "asr 失败: " .. tostring(res) end
    if not res then return "asr 失败: " .. tostring(how) end
    -- 后端标签跟着结果一起回：否则模型会照着 schema 里的 whisper 字样瞎猜是谁转的
    return how and (res .. "  " .. how) or res
end

return { SCHEMA = SCHEMA, run = run_asr }
