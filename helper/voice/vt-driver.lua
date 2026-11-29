-- 让 `lite-lua helper/voice/vt-driver.lua` 能 require("core.voice")：
-- 数据目录按 HOME 推（盒子 HOME=/root，本机是别的），LITE_HOME 可覆盖。
local HOME = os.getenv("HOME") or "/root"
local DATA = os.getenv("LITE_HOME") or (HOME .. "/.local/share/lite")
package.path = DATA .. "/lua/?.lua;" .. DATA .. "/lua/?/init.lua;" .. package.path
local voice = require("core.voice")
local function ms() local f=io.popen("date +%s%3N"); local s=f:read("*l"); f:close(); return tonumber(s) end

local c = voice.cfg()
print(string.format("cfg: fmt=%s mic=%s ff=%s backend=%s tailf=%d minf=%d thr=%d",
  c.fmt, c.mic, c.ff, voice.backend(c), c.tailf, c.minf, c.thr))

local t0 = ms()
local ok, err = voice.start()
if not ok then print("START FAIL: " .. tostring(err)); os.exit(1) end
print("dir = " .. tostring(voice.dir))
print(string.format("start took %.2fs", (ms()-t0)/1000))

local n = 0
while ms() - t0 < 90000 do
  os.execute("sleep 0.15")
  for _, t in ipairs(voice.poll()) do
    n = n + 1
    print(string.format("[+%6.2fs] %s", (ms()-t0)/1000, t))
  end
  if not voice.running() then break end
end
print(string.format("loop ended after %.2fs, %d line(s)", (ms()-t0)/1000, n))
print(string.format("still running = %s", tostring(voice.running())))
