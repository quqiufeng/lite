-- say.lua  CLI 包一层 helper/lib/voice_tts.lua，供守护进程/脚本直接调用
-- 用法: lite-lua say.lua "要说的字" [voice] [volume]
-- 定位 helper/lib/voice_tts.lua：本文件在 helper/voice/ 下，往上退一级就是 helper/（源码树/安装版/盒子都成立）
local HERE = ((debug.getinfo(1, "S") or {}).source or ""):gsub("^@", ""):match("^(.*)/[^/]+$") or "helper/voice"
local TTS = os.getenv("LITE_TTS_LIB") or (HERE .. "/../lib/voice_tts.lua")
local text = (arg and arg[1]) or os.getenv("VOICE_TTS_TEXT")
if not text or text == "" then print("say: 缺少文本"); os.exit(1) end
local f, e = loadfile(TTS)
if not f then print("say: 载入 " .. TTS .. " 失败: " .. tostring(e)); os.exit(1) end
local M = f()
local args = { text = text, play = true }
if arg and arg[2] and arg[2] ~= "" then args.voice = arg[2] end
local vol = (arg and arg[3]) or os.getenv("VOICE_TTS_VOL")
if vol and vol ~= "" then args.volume = tonumber(vol) end
local ok, r = pcall(M.run, args)
if not ok then print("say ERR: " .. tostring(r)); os.exit(1) end
print(tostring(r))
