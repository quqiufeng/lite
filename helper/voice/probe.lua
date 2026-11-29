-- probe.lua — 端到端语音延迟实测：core.voice 起麦 → aplay 放音(声学回环) → 收字打点
local V = require("core.voice")
local function up()
  local f = assert(io.open("/proc/uptime","r")); local s = f:read("*l"); f:close()
  return tonumber(s:match("^[%d%.]+"))
end
local ok, err = V.start()
if not ok then print("START_FAIL " .. tostring(err)); os.exit(1) end
local dir = V.dir
local t0 = up()
print(string.format("START_OK %s", dir))
local wav = os.getenv("PROBE_WAV") or "/tmp/sv.wav"
-- 1.5s 后打点并放音
os.execute(string.format("( sleep 1.5; cut -d' ' -f1 /proc/uptime > %q; exec /usr/bin/aplay -D plughw:2,0 %q ) > %q 2>&1 &",
  dir .. "/play.t", wav, dir .. "/aplay.log"))
local dl, n = t0 + 55, 0
while up() < dl do
  local lines = V.poll()
  for _, l in ipairs(lines) do
    n = n + 1
    local now = up()
    local pf = io.open(dir .. "/play.t", "r")
    local tp = pf and tonumber((pf:read("*l") or ""):match("^[%d%.]+") or "") or nil
    if pf then pf:close() end
    print(string.format("LINE%d  t_start+%.2f  t_play+%s  | %s", n, now - t0,
      tp and string.format("%.2f", now - tp) or "?", l))
    if n >= 3 then dl = 0 break end
  end
  os.execute("sleep 0.1")
end
if n == 0 then print("NO_TEXT (55s 内没出字)") end
os.execute("sleep 0.2")
for _, f in ipairs({"aplay.log","err.log","ff.log"}) do
  local h = io.open(dir .. "/" .. f, "r")
  if h then local s = h:read("*a") or ""; h:close()
    if s ~= "" then print(("-- %s --\n%s"):format(f, s:sub(-500))) end end
end
os.execute(string.format("ls -l %q/*.pcm 2>/dev/null | awk '{print \"  \"$9, $5}'", dir))
V.stop()
print("STOPPED")
