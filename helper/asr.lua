-- helper/asr.lua — 语音转文字，完全本机（whisper.cpp / CPU），无任何网络调用
--   LITE_ASR_CTX       覆盖自动 audio-ctx（帧，10ms/帧）
--   LITE_WHISPER_QUANT 量化后缀，默认 q5_1（off/f16 = 全精度）
--   LITE_ASR_BACKEND   固定 local，无其他取值
-- 本机：whisper.cpp（CPU）
--   LITE_WHISPER_BIN   默认 ~/src/whisper.cpp/build/bin/whisper-cli
--   LITE_WHISPER_MODEL 目录，默认 ~/models/whisper（ggml-tiny/base/small.bin）
local function home() return os.getenv("HOME") or "/root" end

local function bin_path()
    local b = os.getenv("LITE_WHISPER_BIN")
    if b and b ~= "" then return b end
    return home() .. "/src/whisper.cpp/build/bin/whisper-cli"
end

local function model_dir()
    local d = os.getenv("LITE_WHISPER_MODEL")
    if d and d ~= "" then return (d:gsub("/+$", "")) end
    return home() .. "/models/whisper"
end

local function exists(p)
    local f = io.open(p, "rb")
    if f then f:close(); return true end
    return false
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
    description = "语音转文字，完全本机 whisper.cpp（CPU），无任何网络调用。"
        .. "短指令 2-3s 音频约 8-10s 出字；lang=zh/en/auto；model=tiny/base/small/medium。",
    parameters = {
        type = "object",
        properties = {
            path = { type = "string", description = "音频文件路径（wav/mp3/m4a/ogg，任意 ffmpeg/av 能解格式）" },
            backend = { type = "string", enum = { "local" }, description = "仅 local（完全本机，无网络），保留字段兼容旧调用" },
            model = { type = "string", enum = { "tiny", "base", "small", "medium" }, description = "仅本机用，默认 base" },
            lang = { type = "string", description = "语言代码 zh/en/ja…，默认 auto" },
            threads = { type = "number", description = "仅本机用：线程数，默认 4" },
            prompt = { type = "string", description = "仅本机用：初始 prompt（中文默认给简体提示，抑制繁体输出）" },
        },
        required = { "path" },
    },
}

-- ---------- 本机 ----------
local function local_transcribe(args)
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
    local tmpdir = os.getenv("TMPDIR") or "/tmp"
    local tag = string.format("%s/lite-asr-%d", tmpdir:gsub("/+$", ""), os.time())
    local wav = tag .. ".wav"
    local out = tag .. ".out"

    -- whisper.cpp 只吃 16k 单声道 wav；其余格式先转
    run(string.format(
        "ffmpeg -nostdin -loglevel error -y -i %s -ar 16000 -ac 1 -c:a pcm_s16le %s",
        shq(args.path), shq(wav)))
    if not exists(wav) then
        return nil, "ffmpeg 转 wav 失败（本地后端只认 ffmpeg 能解的格式）"
    end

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

local function transcribe(args)
    local path = args.path
    if not path or path == "" then return "asr: 缺少 path" end
    if not exists(path) then return "asr: 文件不存在 " .. path end
    return local_transcribe(args)
end

return {
    schema = SCHEMA,
    run = function(args)
        args = args or {}
        local ok, res = pcall(transcribe, args)
        if not ok then return "asr 失败: " .. tostring(res) end
        return res
    end,
}
