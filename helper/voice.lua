-- helper/voice.lua — 语音/OCR 唯一插件入口（原来散成 tts / asr / ocrfix 三个，2026-11-29 收敛）
--   action=asr   语音转文字（本机 whisper.cpp，无网络）+ path
--   action=tts   文本转语音（本机 piper / sherpa-onnx，无网络）+ text；action=list 列声音
--   action=fix   清掉进程内 ffi.ocr 的模块缓存与 Tools 上的 ocr_module 句柄（换了 OCR 代码不用重启）
-- 省略 action 时按参数猜：有 path → asr，有 text → tts，都没有 → list。
-- 实现都在 helper/lib/ 下（不是插件，不进工具清单）：
--   lib/voice_asr.lua   lib/voice_tts.lua
-- 环境变量见两个 lib 的文件头。
local function helper_dir(env) return (env and env.helper_dir) or "helper" end

local function lib(env, name)
    local dir = helper_dir(env)
    local path = dir .. "/lib/" .. name .. ".lua"
    local ok, mod = pcall(loadfile(path))
    if not ok or type(mod) ~= "table" then
        error("cannot load " .. path .. ": " .. tostring(mod))
    end
    return mod
end

local SCHEMA = {
    name = "voice",
    description = "语音三合一（完全本机，无网络）：asr=语音转文字（whisper.cpp，短指令 2-3s 音频约 8-10s 出字）；"
        .. "tts=文本转语音（中文默认 zh-baker，纯英文默认 en_US-lessac-medium，play=false 只出 wav）；"
        .. "list=列可用声音；fix=清进程内 ffi.ocr 缓存（改过 OCR 代码后用）。"
        .. "省略 action 时：有 path 走 asr，有 text 走 tts。",
    parameters = {
        type = "object",
        properties = {
            action = { type = "string", enum = { "asr", "tts", "list", "fix" },
                description = "asr / tts / list / fix；省略则按 path、text 猜" },
            -- asr
            path = { type = "string", description = "asr：音频文件路径（wav/mp3/m4a/ogg，ffmpeg 能解即可）" },
            model = { type = "string", enum = { "tiny", "base", "small", "medium" }, description = "asr：whisper 模型，默认 base" },
            lang = { type = "string", description = "asr：语言代码 zh/en/ja…，默认 auto" },
            prompt = { type = "string", description = "asr：初始 prompt（中文默认给简体提示，抑制繁体）" },
            backend = { type = "string", enum = { "local" }, description = "asr：仅 local（完全本机），保留兼容旧调用" },
            -- tts
            text = { type = "string", description = "tts：要合成的文本（中文/英文，按句读自动切分）" },
            out = { type = "string", description = "tts：wav 输出路径，默认 /tmp/lite-tts-<时间>.wav" },
            play = { type = "boolean", description = "tts：合完直接放音，默认 true" },
            device = { type = "string", description = "tts：放音设备，默认 plughw:2,0（USB 声卡）" },
            voice = { type = "string", description = "tts：声音名 zh-baker / en_US-lessac-medium / zh_CN-huayan-medium；见 action=list" },
            speed = { type = "number", description = "tts：语速倍率，>1 更快，默认 1.0" },
            volume = { type = "number", description = "tts：放音音量 0-100；省略=不改系统音量" },
            card = { type = "integer", description = "tts：混音器卡号，默认 2（USB LC2100）" },
            speaker = { type = "number", description = "tts：多说话人模型的声音 id，默认 0" },
            noise = { type = "number", description = "tts：noise_scale，默认 0.667" },
            -- 两边共用
            threads = { type = "number", description = "推理线程数，默认 4" },
        },
    },
}

-- 换 OCR 代码后不重启进程：清 ffi.ocr 缓存 + Tools 实例上钉住的句柄
local function ocr_fix()
    local out = {}
    package.loaded["ffi.ocr"] = nil
    out[#out+1] = "package.loaded['ffi.ocr'] cleared"

    local T = package.loaded["core.tools"]
    if not T then
        out[#out+1] = "core.tools NOT loaded (ocr_class_patched=no)"
    else
        if not T._ocrfix_patched and T.ocr then
            local old = T.ocr
            T.ocr = function(self, ...)
                self.ocr_module = nil
                return old(self, ...)
            end
            T._ocrfix_patched = true
        end
        out[#out+1] = "core.tools patched, ocr_module will be re-required"
    end
    return table.concat(out, "; ")
end

return {
    schema = SCHEMA,
    run = function(args, env)
        args = args or {}
        local action = args.action
        if not action or action == "" then
            if args.path and args.path ~= "" then action = "asr"
            elseif args.text and args.text ~= "" then action = "tts"
            else action = "list" end
        end
        args.action = action -- 猜出来的 action 要传下去（voice_tts 自己认 args.action=="list"）
        if action == "fix" then return ocr_fix() end
        if action == "asr" then return lib(env, "voice_asr").run(args) end
        if action == "tts" or action == "list" or action == "speak" then
            return lib(env, "voice_tts").run(args)
        end
        return "voice: 未知 action " .. tostring(action) .. "（asr / tts / list / fix）"
    end,
}
