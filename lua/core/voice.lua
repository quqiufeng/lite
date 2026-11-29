-- voice.lua -- 常驻语音转文本：ffmpeg 录音 → SenseVoice.cpp 转写 → inbox 行
-- voice.start() 起后台 bash 循环；voice.poll() 取新行；voice.stop() 关。
local M = {}

-- lite 的 .env 故意不 setenv（见 core/config.lua），所以只读 os.getenv 会拿到
-- 默认值：bin 指向不存在的 SenseVoice、fmt=pulse（本机无 PulseAudio）→ 语音模式
-- 表面"已开启"实际起不来。这里补上 .env 回退：进程环境优先，缺失查合并后的 .env。
local CFG = (function()
  local ok, m = pcall(require, "core.config")
  if ok and type(m) == "table" then return m end
  return nil
end)()

local function env(k, d)
  local v = os.getenv(k)
  if v and v ~= "" then return v end
  if CFG and CFG.env then
    local ok, w = pcall(CFG.env, k)
    if ok and w and w ~= "" then return w end
  end
  return d
end

-- 多路径候选：SENSEVOICE_BIN/MODEL 显式设了就用它（不存在也照用，报错才指得到用户设的路径），
-- 否则按顺序取第一个存在的。本机是 /opt/SenseVoice.cpp + /data/models 布局，
-- 123 盒子上是 $LITE_HOME/bin + ~/models 布局——同一份代码两边都不必 export。
local function exists(p)
  local f = io.open(p, "r")
  if f then f:close() return true end
  return false
end

local function pick(list)
  for _, p in ipairs(list) do
    if exists(p) then return p end
  end
  return list[1]
end

local function lhome()
  local d = os.getenv("LITE_HOME")
  if d and d ~= "" then return (d:gsub("/+$", "")) end
  return (os.getenv("HOME") or "/root") .. "/.local/share/lite"
end

local function ghome() return os.getenv("HOME") or "/root" end

-- 目录里第一个匹配的文件（模型文件名不固定：量化档 -q4_k/-q5_1/-q8_0/-f16、后缀 .bin/.gguf）。
-- 写死一个名字的代价是「文件明明在却认不出来」，然后静默退成另一个后端。
local function scan_dir(dir, pat)
  local d = (dir:gsub("'", "'\\''"))
  local p = io.popen(string.format("ls -1 '%s'/" .. pat .. " 2>/dev/null", d))
  if not p then return nil end
  local first
  for line in p:lines() do
    if line ~= "" then first = first or line end
  end
  p:close()
  return first
end

-- 三套候选，按存在性挑：本机(SenseVoice) 与 123($LITE_HOME/bin) 都不必设变量
local function sv_bin()
  return pick({ "/opt/SenseVoice.cpp/bin/sense-voice-main", lhome() .. "/bin/sense-voice-main",
    "/usr/local/bin/sense-voice-main" })
end
local function sv_model()
  -- sense-voice-main 只吃 gguf；同目录下的 *.onnx 是 asrd(sherpa) 用的，别混进来。
  local dirs = { "/data/models", ghome() .. "/models/sensevoice", lhome() .. "/models/sensevoice" }
  local hit = scan_dir("/data/models", "sense-voice*.gguf")
  if hit then return hit end
  for _, d in ipairs(dirs) do
    hit = scan_dir(d, "*.gguf")
    if hit then return hit end
  end
  return "/data/models/sense-voice-small-q4_k.gguf"
end
local function wh_bin()
  return pick({ lhome() .. "/bin/whisper-cli", ghome() .. "/src/whisper.cpp/build/bin/whisper-cli",
    "/opt/whisper.cpp/build/bin/whisper-cli", "/usr/local/bin/whisper-cli" })
end
local function wh_model()
  local dirs = { ghome() .. "/models/whisper", lhome() .. "/models/whisper", "/data/models/whisper" }
  local names = { "ggml-base.bin", "ggml-base-q5_1.bin", "ggml-base-q8_0.bin", "ggml-base-f16.bin",
    "ggml-small.bin", "ggml-small-q5_1.bin", "ggml-medium.bin" }
  local list = {}
  for _, d in ipairs(dirs) do
    for _, n in ipairs(names) do list[#list + 1] = d .. "/" .. n end
  end
  for _, p in ipairs(list) do
    if exists(p) then return p end
  end
  -- 名字都不中：按「哪个目录真有 ggml-*.bin」兜底，先 base 再其它
  for _, d in ipairs(dirs) do
    local hit = scan_dir(d, "ggml-base*.bin") or scan_dir(d, "ggml-*.bin")
    if hit then return hit end
  end
  return list[1]
end

-- 分段是自适应的（VAD 在前台 bash 里逐帧做）：说完一段静音 LITE_VOICE_TAIL 秒
-- 才收尾转写，所以一句话说完前不会被打断；LITE_VOICE_CHUNK 只是单段上限。
function M.cfg()
  -- 后端可执行+模型：SenseVoice 缺了但有 whisper-cli 就整套换过去（.bin/ggml 判据见 M.backend）
  local asr_bin, asr_model
  if not os.getenv("SENSEVOICE_BIN") and not exists(sv_bin()) and exists(wh_bin()) then
    asr_bin, asr_model = wh_bin(), wh_model()
  else
    asr_bin, asr_model = sv_bin(), sv_model()
  end
  local c = {
    mic    = env("LITE_VOICE_MIC", env("VOICE_MIC_DEV", "default")),
    fmt    = env("LITE_VOICE_FMT", "pulse"),   -- ffmpeg 输入格式：pulse / alsa
    ff     = env("LITE_FFMPEG", "ffmpeg"),     -- 指定 ffmpeg（PATH 里的静态版可能不带 alsa）
    bin    = env("SENSEVOICE_BIN", asr_bin),
    model  = env("SENSEVOICE_MODEL", asr_model),
    lang   = env("SENSEVOICE_LANG", "auto"),   -- auto 可辨 zh/en/yue/ja/ko
    thread = env("SENSEVOICE_THREADS", "4"),
    -- 兼容层：老代码只认 SenseVoice.cpp 的参数风格(见文件头)。本机没有 SenseVoice，
    -- 换 whisper.cpp 只需改 SENSEVOICE_BIN/MODEL，参数差异在这里分支处理，老分支原样保留。
    backend = env("LITE_VOICE_BACKEND", "auto"),  -- auto / sensevoice / whisper
    prompt  = env("LITE_VOICE_PROMPT", ""),       -- whisper 后端初始提示(抑制繁体)
    secs   = tonumber(env("LITE_VOICE_CHUNK", "20")) or 20,   -- 单段最长秒数
    gate   = tonumber(env("LITE_VOICE_GATE", "-38")) or -38,
    tail   = tonumber(env("LITE_VOICE_TAIL", "1.5")) or 1.5,  -- 尾静音多少秒收一段
    minlen = tonumber(env("LITE_VOICE_MIN", "2")) or 2,       -- 单段最短秒数
    -- 增量分块识别：默认关。实测在本机(环内 RTF≈0.95)打平或更慢——分块要付 0.5s
    -- 重叠的额外算力，正好抵掉"提前起跑"省下的时间；只有 CPU 有余量时才有意义。
    incr   = env("LITE_VOICE_INCR", "0") ~= "0",
    blk    = tonumber(env("LITE_VOICE_BLK", "2")) or 2,     -- 增量识别块长(秒)，太短(<1s)ASR 会瞎猜
    -- 流式通道：逐帧喂 asrd 的 online recognizer（zipformer-14M，RTF≈0.25），
    -- 说完立刻出字。设为 0 退回老的"整段离线识别"逻辑。
    stream = env("LITE_VOICE_STREAM", "1") ~= "0",
  }
  local frame = 0.5                       -- 逐帧判定粒度：0.5s
  c.frame = frame
  c.tailf = math.max(1, math.ceil(c.tail / frame))
  c.minf  = math.max(1, math.ceil(c.minlen / frame))
  c.maxf  = math.max(c.minf + 1, math.ceil(c.secs / frame))
  c.blkf  = math.max(2, math.ceil(c.blk / frame))       -- 增量块：至少 1.0s
  -- dB 门限换算成 s16 满量程 32768 下的 RMS 振幅
  c.thr = math.max(1, math.floor(32768 * 10 ^ (c.gate / 20)))
  return c
end

function M.available()
  local c = M.cfg()
  if not exists(c.bin) then return false, "缺少 ASR 可执行文件: " .. c.bin end
  if not exists(c.model) then return false, "缺少 ASR 模型: " .. c.model end
  if not exists(c.ff) and not exists("/usr/bin/" .. c.ff) then return false, "缺少 ffmpeg: " .. c.ff end
  return true
end

-- 清洗输出：时间戳 / 语言标记 / 纯标点 / 单字符噪声
function M.clean(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("%[%d+%.%d+%-%d+%.%d+%]", " ")
  s = s:gsub("<[^>]->", " ")
  s = s:gsub("%s+", " ")
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  if not s:find("[%w%z\228-\233]") then return nil end
  local rest = s:gsub("[%p%s%d]", "")
  if #rest < 2 then return nil end
  return s
end

-- 逐帧 VAD 分段：ffmpeg 持续出 16k/mono/s16le 裸流 → 每 0.5s 一帧算 RMS →
-- 有声帧攒进 seg.pcm，尾静音满 tailf 帧才收尾；短于 minf 帧的碎片直接丢，
-- 连续说到 maxf 帧强制切。转写在后台并发（最多 2 个），不堵录音管道。
local function script(c, dir, asr)
  return (string.format([==[
#!/bin/bash
cd "%s" || exit 1
FF="%s"             # ffmpeg（静态版可能没 alsa）
BI="%s"             # 后端：sensevoice 时垫片直接吃裸 pcm，省掉一次 ffmpeg 转码
%s                  # ASR：每段起一次 SenseVoice CLI（CPU）
FR=16000            # 0.5s s16le 16k mono
TAIL=%d
MINF=%d
MAXF=%d
THR=%d
INCR=%d             # 1=边说话边分块识别，说完只补最后一块；0=等说完整段识别
RMS=$(command -v lite-rms 2>/dev/null || echo ${LITE_HOME:-${HOME:-/root}/.local/share/lite}/bin/lite-rms)
TTBUSY=${TMPDIR:-/tmp}/lite-tts-busy
[ -x "$RMS" ] || RMS=""
# 流式：说话中逐帧把 pcm 送 asrd 边收边解（RTF≈0.25），尾静音一等到就能立刻出字，
# 延迟只剩"等尾静音"。asrctl 是 C 小客户端，每帧 ~5ms（python 垫片要 40ms）。
CTL=$(command -v asrctl 2>/dev/null || echo ${LITE_HOME:-${HOME:-/root}/.local/share/lite}/bin/asrctl)
[ -x "$CTL" ] || CTL=""
STREAM=%d
[ -n "$CTL" ] || STREAM=0
onl() { "$CTL" "$1" 2>/dev/null; }
# 从 {"ok":1,"text":"...","ms":n} 抠文本
txt() { sed -e 's/.*"text":"//' -e 's/","ms":[0-9]*}.*//' -e 's/\\"/"/g'; }
n=0; active=0; len=0; sil=0; sf=0
boff=0; bk=0         # 块模式：已派发覆盖到的帧 / 块序号
bpids=""             # 还在飞的块进程（不能用裸 wait：会连 ffmpeg 一起等死）
if [ "$INCR" = "1" ]; then CB=%d; else CB=999999; fi
rm -f seg.pcm frame.pcm seg.*.pcm seg.*.wav blk.*.pcm blk.*.txt

# 块与块交界去重：按字符比对，忽略标点空白（UTF-8 安全）
cat > merge.py <<'PYEOF'
import sys, unicodedata
a = sys.argv[1]
b = sys.argv[2]
def junk(ch):
    return unicodedata.category(ch).startswith('P') or ch.isspace()
idx = [i for i, ch in enumerate(b) if not junk(ch)]
acc = [b[i] for i in idx]
ac = [ch for ch in a if not junk(ch)]
k = min(len(ac), len(acc))
cut = -1
for i in range(k, 0, -1):
    if ac[-i:] == acc[:i]:
        cut = idx[i - 1] + 1
        break
if cut < 0:
    sys.stdout.write(a + b)
else:
    sys.stdout.write(a.rstrip('，。、！？：；,.!?:; ') + b[cut:])
PYEOF

# 切一块交给 asrd：src=源 pcm，a=起始帧，e=结束帧(不含)。块间留 1 帧重叠给 ASR 上下文。
blk_start() {
  local src=$1 a=$2 e=$3
  [ "$e" -gt "$a" ] || return 0
  local k=$bk
  dd if="$src" of=blk.$k.pcm bs=$FR skip=$a count=$(( e - a )) 2>/dev/null || return 0
  [ -s blk.$k.pcm ] || return 0
  bk=$((bk+1)); boff=$e
  ( out=$(asr blk.$k.pcm 2>>err.log < /dev/null); printf '%%s' "$out" > blk.$k.txt; rm -f blk.$k.pcm ) &
  bpids="$bpids $!"
}

# 段说完了：把还没派发的那截也切出去。碎块（<1.0s）会瞎猜，往前退到整块再切。
end_blocks() {
  local src=$1 use=$2
  if [ "$boff" -ge "$use" ]; then return 0; fi
  if [ "$boff" -eq 0 ]; then
    blk_start "$src" 0 "$use"; return 0
  fi
  local a=$(( boff > 1 ? boff - 1 : 0 ))
  if [ $(( use - a )) -lt 4 ] && [ "$use" -ge 4 ]; then a=$(( use - 4 )); fi
  blk_start "$src" "$a" "$use"
}

flush() {
  local f="seg.$n" use=$(( sf < len ? sf + 1 : sf ))
  active=0; len=0; sil=0
  if [ ! -s seg.pcm ]; then return; fi
  mv -f seg.pcm "$f.pcm"
  n=$((n+1))
  if [ "$STREAM" = "1" ]; then
    # SF 前补 1.0s 静音：在线模型缺尾部上下文会吞掉最后几个字（"发给我"→丢）
    dd if=/dev/zero of=pad.pcm bs=$FR count=2 2>/dev/null
    onl "SA $PWD/pad.pcm" >/dev/null 2>&1
    local o=$(onl SF | txt)
    if [ -n "$o" ]; then
      boff=0; bk=0; rm -f "$f.pcm" blk.*.pcm blk.*.txt
      printf '%%s\n' "$o" >> inbox.txt
      return
    fi
  fi
  end_blocks "$f.pcm" "$use"
  local p
  for p in $bpids; do wait "$p" 2>/dev/null; done
  bpids=""
  local out="" t i=0
  while [ "$i" -lt "$bk" ]; do
    if [ -s blk.$i.txt ]; then
      t=$(cat blk.$i.txt)
      if [ -z "$out" ]; then out="$t"; else out=$(python3 merge.py "$out" "$t" 2>>err.log); fi
    fi
    rm -f blk.$i.txt blk.$i.pcm
    i=$((i+1))
  done
  boff=0; bk=0
  if [ -n "$out" ]; then
    rm -f "$f.pcm"
    printf '%%s\n' "$out" >> inbox.txt
    return
  fi
  # 兜底：整段重跑
  (
    if [ "$BI" = "sensevoice" ]; then
      out=$(asr "$f.pcm" 2>>err.log < /dev/null)
      [ -n "$out" ] && printf '%%s\n' "$out" >> inbox.txt
    elif "$FF" -nostdin -hide_banner -loglevel error -f s16le -ar 16000 -ac 1 -i "$f.pcm" -y "$f.wav" 2>>err.log < /dev/null; then
      out=$(asr "$f.wav" 2>>err.log < /dev/null)
      [ -n "$out" ] && printf '%%s\n' "$out" >> inbox.txt
    else
      echo "conv-fail" >> err.log
    fi
    rm -f "$f.pcm" "$f.wav"
  ) &
}

while [ ! -f stop ]; do
  if ! dd of=frame.pcm bs=$FR count=1 iflag=fullblock 2>/dev/null; then break; fi
  if [ "$(stat -c %%s frame.pcm)" -lt $FR ]; then break; fi
  # TTS 自听门：喇叭在放音时丢掉麦克风帧（含复位当前句），否则会把自己念的话当指令再执行一遍
  if [ -e "$TTBUSY" ] && [ "$(cat "$TTBUSY" 2>/dev/null || echo 0)" -gt "$(date +%%s)" ]; then
    if [ $active -eq 1 ]; then active=0; len=0; sil=0; boff=0; bk=0; rm -f seg.pcm blk.*.pcm blk.*.txt; onl "SR" >/dev/null 2>&1; fi
    continue
  fi
  if [ -n "$RMS" ]; then r=$("$RMS" frame.pcm); else r=$(od -An -v -td2 frame.pcm | awk '{for(i=1;i<=NF;i++){v=$i; s+=v*v; k++}} END{printf "%%d", (k?sqrt(s/k):0)}'); fi
  if [ "${r:-0}" -lt $THR ]; then
    if [ $active -eq 1 ]; then
      # 尾静音必须留在 seg.pcm：去掉后 ASR 会吃掉最后一个字（实测"关掉"→"关"）
      cat frame.pcm >> seg.pcm
      len=$((len+1)); sil=$((sil+1))
      # 流式：尾静音前 2 帧也送，末字常落在这两帧里（否则"会"被吃掉）
      if [ "$STREAM" = "1" ] && [ $sil -le 2 ]; then
        onl "SA $PWD/frame.pcm" >/dev/null 2>&1
      fi
      if [ $sil -eq 1 ] && [ "$STREAM" != "1" ]; then
        end_blocks seg.pcm "$sf"     # 说完了：最后一块立刻切出去，等 TAIL 静音走完正好出结果
      fi
      if [ $sil -ge $TAIL ]; then
        if [ $len -ge $MINF ]; then flush; else active=0; len=0; sil=0; boff=0; bk=0; rm -f seg.pcm blk.*.pcm blk.*.txt; fi
      fi
    fi
  else
    if [ $active -eq 0 ]; then
      active=1; len=0; sil=0; sf=0; boff=0; bk=0
      rm -f seg.pcm blk.*.pcm blk.*.txt
      if [ "$STREAM" = "1" ]; then
        onl SBEGIN >/dev/null
        # 先喂 0.5s 静音垫底：在线模型缺前导上下文会吞掉第一个字（实测"请"丢）
        dd if=/dev/zero of=sil.pcm bs=$FR count=1 2>/dev/null
        onl "SA $PWD/sil.pcm" >/dev/null 2>&1
      fi
    fi
    cat frame.pcm >> seg.pcm
    len=$((len+1)); sil=0; sf=$((sf+1))
    if [ "$STREAM" = "1" ]; then
      onl "SA $PWD/frame.pcm" >/dev/null 2>&1
    elif [ "$(jobs -rp | wc -l)" -eq 0 ] && [ $(( len - boff )) -ge $CB ]; then
      blk_start seg.pcm $(( boff > 1 ? boff - 1 : 0 )) "$len"
    fi
    if [ $len -ge $MAXF ]; then flush; fi
  fi
done < <("$FF" -nostdin -hide_banner -loglevel error -f %s -i "%s" -ar 16000 -ac 1 -f s16le pipe:1 2>>ff.log)
if [ $active -eq 1 ] && [ $len -ge $MINF ]; then flush; fi
wait
]==], dir, c.ff, M.backend(c), asr, c.tailf, c.minf, c.maxf, c.thr, c.incr and 1 or 0, c.stream and 1 or 0, c.blkf, c.fmt, c.mic))
end

-- 识别输入框里的语音指令：整行是标记，或标记跟在本轮转写文字后面。
-- 关闭动词与其它模式共用（tui/modecmd）：#退出语音模式 / #退出语音；
-- 裸 #退出 归 tui/loop 统一处理（关掉所有开着的模式），这里只留转写尾巴那种写法。
function M.command(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  if s == "#语音模式" or s:match("%s#语音模式$") then return "toggle" end
  if s:match("%s#退出$") or s:match("%s#退出语音$") then return "off" end
  local ok, ModeCmd = pcall(require, "tui.modecmd")
  if ok and ModeCmd.is(s, { "语音" }) then return "off" end
  return nil
end

-- 后端判定：按可执行文件名 / 模型名自动认（auto 时），显式给了就听显式的。
local function basename(p)
  return ((p or ""):gsub("\\", "/"):match("([^/]+)$")) or p or ""
end

function M.backend(c)
  c = c or M.cfg()
  if c.backend and c.backend ~= "" and c.backend ~= "auto" then return c.backend end
  if basename(c.bin):find("whisper") then return "whisper" end
  if (c.model or ""):find("ggml") or (c.model or ""):match("%.bin$") then return "whisper" end
  return "sensevoice"
end

-- 写进 loop.sh 的 asr() 函数体：每段起一次 CLI。
-- SenseVoice: 固定 -ng（CPU 推理）：0.35s/段，不吃显存。
-- whisper.cpp: -nt 去时间戳、-np 去进度条；束搜保持默认（实测贪心 -bs 1 -bo 1
-- 反而更慢更不准，把"语音"听成"鱼阴"，所以不传）。
local function asr_cmd(c)
  if M.backend(c) == "whisper" then
    local args = string.format('-m %q -f "$1" -l %s -t %s -nt -np',
      c.model, c.lang, c.thread)
    local p = c.prompt
    if (p == nil or p == "") and (c.lang == "zh" or c.lang == "cmn") then
      p = "以下是普通话的句子，使用简体中文。常用词：项目评审、材料、邮箱、会议、日程、待办、通知。"
    end
    if p and p ~= "" then args = args .. string.format(' --prompt %q', p) end
    return string.format("asr() { %q %s; }", c.bin, args)
  end
  return string.format("asr() { %q -m %q -f \"$1\" -l %s -t %s -ng; }",
    c.bin, c.model, c.lang, c.thread)
end

-- 起常驻循环；重复 start 幂等
-- loop 是 setsid 起的后台进程：若因麦克风被别的程序独占而秒退，光看 M.handle
-- 非空会在 UI 留下"语音模式已开启"的假状态（用户对着说话毫无反应）。所以探活。
local function alive(pid)
  if not pid or pid <= 0 then return false end
  local rc = os.execute(string.format("kill -0 %d 2>/dev/null", pid))
  return rc == 0 or rc == true
end

-- 清理上一代 lite 留下的孤儿循环：重启后 TUI 的 voice_on 清零，但后台 bash 还活着、
-- 占着麦克风，不清理的话新循环的 ffmpeg 会秒退（Device or resource busy）。
-- 只认「首词 bash、次词 = 某路径/loop.sh」的进程，绝不用宽匹配 —— 按组杀太容易连坐自己。
local function is_voice_loop(cl)
  local w = {}
  for t in cl:gmatch("[^%z%s]+") do w[#w + 1] = t if #w >= 2 then break end end
  if #w < 2 then return false end
  local base = w[1]:match("([^/]+)$") or w[1]
  if base ~= "bash" and base ~= "sh" then return false end
  if not w[2]:match("/loop%.sh$") then return false end
  return true
end

local function reap_orphans()
  local ph = io.popen("ls -d /proc/[0-9]* 2>/dev/null")
  if not ph then return end
  local killed = 0
  local me = tostring(M.pid or "")
  for d in ph:lines() do
    local pid = d:match("(%d+)$")
    local fh = pid and io.open(d .. "/cmdline", "rb")
    if fh then
      local cl = (fh:read("*a") or ""):gsub("%z", " ")
      fh:close()
      if pid ~= me and is_voice_loop(cl) then
        -- 只有自己是组长(pgid==pid)才按组杀，否则单杀，避免连坐别人的组
        local st = io.open("/proc/" .. pid .. "/stat", "r")
        local pgrp = nil
        if st then
          local line = st:read("*l") or ""
          st:close()
          local rest = line:match("%)%s+(.*)$") or ""
          local f = {}
          for t in rest:gmatch("%S+") do f[#f + 1] = t end
          pgrp = f[3]   -- rest 里: 1=state 2=ppid 3=pgrp
        end
        if pgrp and pgrp == pid then
          os.execute("kill -TERM -" .. pid .. " 2>/dev/null")
        else
          os.execute("kill -TERM " .. pid .. " 2>/dev/null")
        end
        killed = killed + 1
      end
    end
  end
  ph:close()
  if killed > 0 then os.execute("sleep 0.8") end
end

function M.start()
  if M.handle and M.running() then return true end
  reap_orphans()
  local ok, err = M.available()
  if not ok then return false, err end
  local c = M.cfg()
  local dir = string.format("/tmp/lite-voice-%d", os.time())
  os.execute("mkdir -p " .. dir)
  M.dir = dir
  M.offset = 0
  local asr = asr_cmd(c)
  local sp = dir .. "/loop.sh"
  local f = assert(io.open(sp, "w"))
  f:write(script(c, dir, asr))
  f:close()
  os.remove(dir .. "/stop")
  local cmd = string.format(
    "setsid bash %q < /dev/null > %q 2>&1 & echo $! > %q",
    sp, dir .. "/out.log", dir .. "/pid")
  os.execute(cmd)
  local pf = io.open(dir .. "/pid", "r")
  M.pid = pf and tonumber((pf:read("*l") or ""):match("%d+")) or nil
  if pf then pf:close() end
  M.handle = M.pid or -1
  -- 起来后立刻探活：麦克风被独占时 ffmpeg 秒退，必须当场报错，
  -- 不能记个 pid 就当"已开启"（否则 UI 显示在听、实际一个字节没采）。
  for _ = 1, 5 do
    if alive(M.pid) then return true end
    os.execute("sleep 0.2")
  end
  local detail = ""
  for _, f in ipairs({ "ff.log", "err.log", "out.log" }) do
    local fh = io.open(dir .. "/" .. f, "r")
    if fh then
      local s = fh:read("*a") or ""
      fh:close()
      if s ~= "" then detail = detail .. f .. ": " .. s:sub(-400) .. "\n" end
    end
  end
  M.handle, M.pid = nil, nil
  return false, "语音采集启动后立即退出（多半是麦克风被别的进程独占）\n" .. detail
end

function M.running()
  if not M.handle then return false end
  -- 进程已死就清掉状态并通知 UI 同步，避免残留"已开启"假象
  if M.pid and not alive(M.pid) then
    M.handle, M.pid = nil, nil
    if M.on_stop then pcall(M.on_stop) end
    return false
  end
  return true
end

function M.stop()
  if not M.dir then M.handle = nil return true end
  local f = io.open(M.dir .. "/stop", "w")
  if f then f:write("1") f:close() end
  if M.pid then os.execute("kill " .. M.pid .. " 2>/dev/null") end
  M.handle, M.pid = nil, nil
  -- 外部(插件等)停语音时通知 UI 同步状态,避免 TUI 以为还在听
  if M.on_stop then pcall(M.on_stop) end
  return true
end

-- 取新转写行（不清空已读部分）
function M.poll()
  if not M.dir then return {} end
  local f = io.open(M.dir .. "/inbox.txt", "r")
  if not f then return {} end
  local data = f:read("*a") or ""
  f:close()
  data = data:sub((M.offset or 0) + 1)
  M.offset = (M.offset or 0) + #data
  local out = {}
  for line in data:gmatch("[^\n]+") do
    local t = M.clean(line)
    if t then out[#out + 1] = t end
  end
  return out
end

function M.last_error()
  if not M.dir then return nil end
  local f = io.open(M.dir .. "/err.log", "r")
  if not f then return nil end
  local s = f:read("*a") or ""
  f:close()
  return s ~= "" and s or nil
end

return M
