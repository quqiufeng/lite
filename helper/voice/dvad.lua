-- dvad.lua  resident voice-activity recorder -> whisper ASR
-- 用法: lite-lua dvad.lua [--dev plughw:4,0] [--model tiny|base] [--say 0|1]
-- 产物: $VOICE_DIR/log.jsonl (每行一条 JSON), $VOICE_DIR/latest.txt
local ffi = require("ffi")
local bit = require("bit")

local A = {}
for i = 1, #(arg or {}) do
  local k, v = tostring((arg or {})[i]):match("^%-%-(%w+)=(.*)$")
  if k then A[k] = v end
end

local DEV      = A.dev or os.getenv("VOICE_DEV") or "plughw:4,0"
local MODELN   = A.model or os.getenv("VOICE_MODEL") or "tiny"
local SAY      = (A.say or os.getenv("VOICE_SAY") or "1") == "1"
local RATE     = tonumber(A.rate or 16000)
local DIR      = A.dir or os.getenv("VOICE_DIR") or "/tmp/lite-voice"
local WHISPER  = os.getenv("LITE_WHISPER_BIN") or "/usr/local/bin/whisper-cli"

-- 本文件的目录 → helper/voice/，用来自定位同目录的 say.lua 与 lite 自带的 lite-lua。
-- 原来是写死的 /root/.local/share/lite/tools/lite-lua + /root/helper/voice/say.lua，
-- 换机器就废；优先 LITE_SAY_CLI 环境变量覆盖。
local HERE = ((debug.getinfo(1, "S") or {}).source or ""):gsub("^@", ""):match("^(.*)/[^/]+$") or "helper/voice"
local SAY_CLI = (function()
  local e = os.getenv("LITE_SAY_CLI")
  if e and e ~= "" then return e end
  local data = os.getenv("LITE_HOME") or ((os.getenv("HOME") or "/root") .. "/.local/share/lite")
  for _, lua in ipairs({ data .. "/tools/lite-lua", data .. "/lite-lua" }) do
    local f = io.open(lua, "rb")
    if f then f:close(); return lua .. " " .. HERE .. "/say.lua" end
  end
  return "luajit " .. HERE .. "/say.lua"      -- 最后兜底：LuaJIT 直接在 PATH 里
end)()

local MODEL = os.getenv("LITE_WHISPER_MODEL")
if not MODEL then
  -- 模型目录：$LITE_WHISPER_MODEL（整个目录）> ~/models/whisper（盒子与本机同布局）
  local dir = os.getenv("LITE_MODELS") and (os.getenv("LITE_MODELS") .. "/whisper")
           or ((os.getenv("HOME") or "/root") .. "/models/whisper")
  local c = dir .. "/ggml-" .. MODELN .. "-q5_1.bin"
  local f = io.open(c, "rb")
  if f then f:close(); MODEL = c else MODEL = dir .. "/ggml-base-q5_1.bin" end
end

os.execute("mkdir -p " .. DIR)

local function log(...)
  local t = os.date("%H:%M:%S")
  print("[dvad " .. t .. "] " .. table.concat({...}, " "))
  io.stdout:flush()
end

local function write_wav(path, pcm, rate)
  local n = #pcm
  local h = {}
  local function u32(v) h[#h+1] = string.char(v%256, math.floor(v/256)%256, math.floor(v/65536)%256, math.floor(v/16777216)%256) end
  local function u16(v) h[#h+1] = string.char(v%256, math.floor(v/256)%256) end
  local function s(sv) h[#h+1] = sv end
  s("RIFF"); u32(36 + n); s("WAVEfmt "); u32(16); u16(1); u16(1)
  u32(rate); u32(rate*2); u16(2); u16(16); s("data"); u32(n)
  local f = assert(io.open(path, "wb"))
  f:write(table.concat(h)); f:write(pcm); f:close()
end

local function jsonq(s)
  s = s:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('[\r\n\t]', ' ')
  return '"' .. s .. '"'
end

-- 帧参数: 32ms
local FRAME_N = math.floor(RATE * 32 / 1000)   -- 512 samples
local FRAME_B = FRAME_N * 2                     -- 1024 bytes
local PREROLL = 6                               -- ~192ms
local HANG_F  = 28                              -- ~900ms 静音结束
local MIN_F   = 12                              -- 最短 ~384ms
local MAX_F   = 480                             -- 最长 ~15s

local function rms(ptr, n)
  local s = 0
  for i = 0, n-1 do
    local v = ptr[i]
    s = s + v*v
  end
  return math.sqrt(s/n)
end

local function asr(wav)
  local out = os.tmpname()
  local cmd = string.format("%s -m %s -f %s -l zh -nt --prompt '以下是普通话的句子。' > %s 2>/dev/null",
    WHISPER, MODEL, wav, out)
  local t0 = os.clock()
  os.execute(cmd)
  local f = io.open(out, "rb"); local txt = f and f:read("*a") or ""; if f then f:close() end
  os.remove(out)
  txt = txt:gsub("%s+$", ""):gsub("^%s+", "")
  return txt, os.clock() - t0
end

log(string.format("dev=%s model=%s say=%s dir=%s", DEV, MODEL, tostring(SAY), DIR))
local pipe = io.popen(string.format(
  "arecord -q -D %s -f S16_LE -r %d -c 1 -t raw 2>/dev/null", DEV, RATE), "r")
if not pipe then log("ERR arecord 起不来"); os.exit(1) end

local fbuf = ffi.new("int16_t[?]", FRAME_N)
local function frame()
  local c = 0
  while c < FRAME_B do
    local chunk = pipe:read(FRAME_B - c)
    if not chunk or #chunk == 0 then return nil end
    ffi.copy(ffi.cast("char*", fbuf) + c, chunk, #chunk)
    c = c + #chunk
  end
  return rms(fbuf, FRAME_N)
end

-- 噪声地板自适应
local floor = 250
local state = "idle"
local buf = {}
local tail, hit, nframes = 0, 0, 0
local seq = 0

log("listening ...")
while true do
  local r = frame()
  if not r then log("arecord 断了"); break end

  local thr = math.max(floor * 3.0, 450)

  if state == "idle" then
    floor = floor * 0.97 + r * 0.03
    if r > thr then
      state, buf, tail, hit, nframes = "rec", {}, 0, 0, 0
      -- 预滚不好补（流式），先记下本帧
      buf[#buf+1] = ffi.string(ffi.cast("char*", fbuf), FRAME_B)
      nframes = 1
    end
  else
    buf[#buf+1] = ffi.string(ffi.cast("char*", fbuf), FRAME_B)
    nframes = nframes + 1
    if r > thr * 0.65 then hit = hit + 1; tail = 0 else tail = tail + 1 end

    if (tail >= HANG_F and nframes >= MIN_F) or nframes >= MAX_F then
      local pcm = table.concat(buf)
      buf = {}
      local dur = nframes * 32 / 1000
      if dur >= 0.35 then
        seq = seq + 1
        local wav = string.format("%s/%s-%03d.wav", DIR, os.date("%H%M%S"), seq)
        write_wav(wav, pcm, RATE)
        local txt, dt = asr(wav)
        if txt and #txt > 0 then
          local line = string.format('{"ts":"%s","dur":%.1f,"asr_s":%.1f,"text":%s}',
            os.date("%Y-%m-%dT%H:%M:%S"), dur, dt, jsonq(txt))
          local lf = io.open(DIR .. "/log.jsonl", "a")
          if lf then lf:write(line .. "\n"); lf:close() end
          local sf = io.open(DIR .. "/latest.txt", "w")
          if sf then sf:write(txt .. "\n"); sf:close() end
          log(string.format("%.1fs -> [%s] (asr %.1fs)", dur, txt, dt))
          if SAY then
            local q = "'" .. txt:gsub("'", "'\\''") .. "'"
            local p = io.popen(SAY_CLI .. " " .. q .. " 2>/dev/null")
            if p then p:read("*a"); p:close() end
          end
        else
          log(string.format("%.1fs -> (空)", dur))
        end
        os.remove(wav)
      end
      state = "idle"
    end
  end
end
pipe:close()
