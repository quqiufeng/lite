-- helper/lib/box.lua — 盒子（x96src）三个自动化 socket 的胶水层
--
-- 盒子上的 app 各自开 Unix socket（不是 xdotool 抓屏），协议极简：**发一行、收一行**。
--   /tmp/desktop-automation.sock      桌面：JSON  {"cmd":"brief|state|list|click|key|call"}
--   /tmp/native-reader-automation.sock 阅读器：JSON {"cmd":"ping|list|state|click|call"}
--   /tmp/play.sock                    播放器：**纯文本** status|pause|resume|vol ±N|seek N|quit
-- 三类都是「一行去一行回」，所以只用一条 luajit 转发脚本，不复刻协议。
--
-- 为什么用 luajit + FFI：盒子本来就有 luajit（M.luajit() 就是找它），AF_UNIX 的
-- socket/connect/send/recv 四个 libc 符号就够，不必依赖盒子上有 python3。
-- （早先版本用的是 python3 —— 当时 socat/nc 都没装，走过一次弯路：把"socat 缺失"
-- 读成了"socket 已死"。2026-12-10 换成 luajit，v2→v3。）
-- 为什么把脚本先落到 /tmp 再调用、而不是每次 `luajit -e`：ssh 会把命令串交给远端
-- shell 再解析一遍，嵌套引号在 JSON 载荷上必踩坑。落一次盘，之后只传裸路径。
--
-- 全部操作走 ssh（免密已配好）。主机名可用 LITE_BOX_HOST 覆盖。

local cjson = require("cjson")

local M = {}

-- 盒子地址：**本机 IP 前三段 + .125**，每次现拼（见 lanip.lua）。
--
-- 历史坑，别退回去写死主机名：
--   盒子从 192.168.1.121（x96src）挪到 .125（x96x3/sm1），别名 x96src 指向的 .121
--   已 No route to host，症状是 "no luajit/ssh on x96src"——看着像盒子缺 luajit，
--   其实是主机名失效。而写死 "192.168.1.125" 也不牢：路由重启换网段就全废。
-- 所以只记末段 125，前三段跟本机走。LITE_BOX_HOST 整串覆盖（远端跨网段调试用）。
local function li()
    local src = ((debug.getinfo(1, "S") or {}).source or ""):gsub("^@", "")
    local dir = src:match("^(.*)/[^/]+$") or "helper/lib"
    local f = loadfile(dir .. "/lanip.lua")
    if not f then return nil end
    local ok, mod = pcall(f)
    return ok and mod or nil
end
local lanip = li()
M.BOX_LAST = tonumber(os.getenv("LITE_BOX_LAST") or 125)
M.host = os.getenv("LITE_BOX_HOST") or (lanip and lanip.host(M.BOX_LAST)) or "x96x3"

-- 裸 IP 拿不到 ~/.ssh/config 别名里的登录参数（Host x96x3 段里有 User root +
-- IdentityFile），不补的话 ssh 会用本机用户名 quqiufeng 去试，回 Permission
-- denied (publickey)——看着像盒子没开 ssh，其实是用户名不对（2026-12-10 踩）。
-- 所以登录参数在这里显式带上，主机名/裸 IP 两条路都能走。
M.user = os.getenv("LITE_BOX_USER") or "root"
M.key = os.getenv("LITE_BOX_KEY") or ((os.getenv("HOME") or "") .. "/.ssh/id_ed25519")
M.target = M.user .. "@" .. M.host
-- 注意：M.ssh_opts 在下面 shq() 定义之后才装配（这里引 shq 会是 nil）。
M.DESKTOP = "/tmp/desktop-automation.sock"
M.READER = "/tmp/native-reader-automation.sock"
M.PLAY = "/tmp/play.sock"

local LUA_PATH = "/tmp/lite-box-sock.lua"

-- 一行去一行回。不要在这里加单引号：脚本要能被外层 shell 安全包裹。
-- 第一行是版本戳：盒子上可能留着旧脚本，ensure_lua 靠它判断要不要覆盖
-- （只判 test -s 会被旧版本卡住，改完不生效——踩过一次）。
-- 为什么不 python：盒子本来就有 luajit（本文件下面的 M.luajit() 就在用它跑脚本），
-- 而 AF_UNIX + send/recv 用 FFI 三十行就够，省掉「盒子上必须有 python3」这条隐式依赖、
-- 也省掉解释器启动。v2(python) → v3(luajit) 是纯等价替换：同样「一行去一行回」，
-- 同样 __SOCKERR__ 哨兵，多的是 SO_RCVTIMEO（v2 靠 settimeout，v3 靠 setsockopt，
-- 否则 app 不该答时会挂到外层 ssh 的 timeout 才断）。
-- 外层 [[ ]] 会被内层 ffi.cdef[[ ]] 提前截断，所以用 [==[ ]==]。
local LUA_VER = "lite-box-sock v3"
local LUA = [==[
-- lite-box-sock v3
local ffi = require("ffi")
ffi.cdef[[
typedef unsigned short sa_family_t;
struct sockaddr_un { sa_family_t sun_family; char sun_path[108]; };
struct timeval { long tv_sec; long tv_usec; };
int socket(int, int, int);
int connect(int, const void *, unsigned int);
long send(int, const void *, unsigned long, int);
long recv(int, void *, unsigned long, int);
int setsockopt(int, int, int, const void *, unsigned int);
int close(int);
]]
local AF_UNIX, SOCK_STREAM = 1, 1
local SOL_SOCKET, SO_RCVTIMEO = 1, 20
local path = arg[1] or "/tmp/desktop-automation.sock"
local sec = tonumber(arg[2]) or 8
local fd = ffi.C.socket(AF_UNIX, SOCK_STREAM, 0)
if fd < 0 then io.write("__SOCKERR__ socket") return end
local sa = ffi.new("struct sockaddr_un")
sa.sun_family = AF_UNIX
ffi.copy(sa.sun_path, path)
if ffi.C.connect(fd, ffi.cast("const void *", sa), ffi.sizeof("struct sockaddr_un")) ~= 0 then
    io.write("__SOCKERR__ connect") return
end
local tv = ffi.new("struct timeval", math.floor(sec), 0)
ffi.C.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, tv, ffi.sizeof("struct timeval"))
local msg = (io.read("*a") or ""):gsub("^%s+", ""):gsub("%s+$", "") .. "\n"
ffi.C.send(fd, msg, #msg, 0)
local buf = ffi.new("char[65536]")
local out = {}
while true do
    local n = ffi.C.recv(fd, buf, 65536, 0)
    if n <= 0 then break end
    local chunk = ffi.string(buf, n)
    out[#out + 1] = chunk
    if chunk:find("\n", 1, true) then break end
end
ffi.C.close(fd)
io.write(table.concat(out))
]==]

local function shq(s)
    s = tostring(s or "")
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- ssh 登录参数：显式 user + key，裸 IP 与别名走同一条路（见上面 M.target 的注释）。
--
-- 为什么要 ControlMaster：一次 box 操作常常要 2~3 个 ssh（ensure_lua 探版本 +
-- 发 socket 命令 [+ 回读 brief]），每次都要重新握手。实测到 125：裸 4 次 5.37s，
-- 复用连接后同样 4 次 1.40s。握手 1.3s/次 在 TUI 里就是「按一下卡一秒」，
-- 一次 state 冷启动 4s 全耗在握手上（不是盒子慢，也不是 socket 慢）。
-- ControlPersist=120 让主连接闲置两分钟才断；socket 落 /tmp，多实例互不干扰
-- （路径里带 host，125 与 123 各自一条）。
M.cm_path = string.format("/tmp/lite-box-cm-%s.sock",
    (tostring(M.host):gsub("[^%w_.-]", "_")))
M.ssh_opts = string.format(
    "-o BatchMode=yes -o ConnectTimeout=6 -o IdentitiesOnly=yes -o StrictHostKeyChecking=no"
    .. " -o ControlMaster=auto -o ControlPath=%s -o ControlPersist=120 -i %s",
    shq(M.cm_path), shq(M.key))

-- 跑远端命令。stdin_data 走临时文件重定向（io.popen 不能同时喂 stdin 和读 stdout）。
local function ssh(remote_cmd, stdin_data, timeout)
    timeout = timeout or 20
    local tf, redir = nil, ""
    if stdin_data then
        tf = os.tmpname()
        local f = assert(io.open(tf, "wb"))
        f:write(stdin_data)
        f:close()
        redir = " < " .. shq(tf)
    else
        -- 显式掐断 stdin：io.popen 会把 lite 自己的 stdin 继承给 ssh/TUI 的终端，
        -- ssh 就去抢键盘输入（严重时按键被吃掉、看着像卡死）。远端命令本来也不读
        -- stdin，所以统一接 /dev/null，比加 `-n` 更稳（有 stdin_data 时那条路要重定向文件）。
        redir = " < /dev/null"
    end
    local cmd = string.format("timeout %d ssh %s %s %s%s 2>&1",
        timeout, M.ssh_opts, shq(M.target), shq(remote_cmd), redir)
    local p = io.popen(cmd, "r")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    if tf then os.remove(tf) end
    return out
end

M.ssh = ssh

local lua_ready = false

local function ensure_lua()
    if lua_ready then return true end
    -- 判版本戳而不是判存在：旧脚本留在 /tmp 会让新逻辑静默失效
    local chk = ssh("head -1 " .. LUA_PATH .. " 2>/dev/null")
    if not chk:find(LUA_VER, 1, true) then
        ssh("cat > " .. LUA_PATH, LUA)
        local again = ssh("head -1 " .. LUA_PATH .. " 2>/dev/null")
        if not again:find(LUA_VER, 1, true) then
            error("box: 无法在 " .. M.host .. " 落转发脚本（ssh 不通？）: " .. chk:sub(1, 200))
        end
    end
    lua_ready = true
    return true
end

-- 给 socket 发一行文本（JSON 或纯文本都行），解回一行 JSON。
-- 返回 table, err
function M.line(sock, text, timeout)
    local oke = pcall(ensure_lua)
    if not oke then return nil, "no luajit/ssh on " .. M.host end
    local out = ssh(string.format("%s %s %s %d", M.luajit(), LUA_PATH, sock, timeout or 8),
        text, (timeout or 8) + 12)
    out = tostring(out or ""):gsub("%s+$", "")
    local sockerr = out:match("__SOCKERR__%s+(%S+)")
    if sockerr then
        return nil, string.format("%s 上没有 %s（对应的 app 没起？）", M.host, sock)
    end
    if out == "" then return nil, "socket 无应答（app 没起？" .. sock .. "）" end
    local ok, v = pcall(cjson.decode, out)
    if not ok then return nil, out:sub(1, 300) end
    return v
end

-- JSON 命令
function M.json(sock, tbl, timeout)
    local ok, body = pcall(cjson.encode, tbl)
    if not ok then return nil, "encode failed" end
    return M.line(sock, body, timeout)
end

function M.desktop(tbl, timeout) return M.json(M.DESKTOP, tbl, timeout) end
function M.reader(tbl, timeout) return M.json(M.READER, tbl, timeout) end
function M.player(text, timeout) return M.line(M.PLAY, text, timeout) end

-- 盒子上跑命令（逃生口）
function M.exec(cmd, timeout) return ssh(cmd, nil, timeout) end

-- ── 盒子上「已经封装好的 lua 脚本」：不在这里复刻协议，ssh 过去按名跑 ────────
-- 三个入口各有各的壳，别混：
--   /opt/reader/tools/reader-agent  阅读器 CLI（自带 LUA_CPATH，cjson 在 /opt/reader/lib）
--   /root/cdp/cdp_do.lua            浏览器 CDP 执行器（零依赖，只用 bit/ffi）
--   /tmp/keybd.sock                 遥控守护（JSON 一行去一行回，M.json 就够）
M.READER_AGENT = os.getenv("LITE_BOX_READER_AGENT") or "/opt/reader/tools/reader-agent"
M.CDP = os.getenv("LITE_BOX_CDP") or "/root/cdp/cdp_do.lua"
M.CDP_PORT = tonumber(os.getenv("LITE_BOX_CDP_PORT") or 9222)
M.KEYBD = "/tmp/keybd.sock"

-- 自己起的 `luajit -e` 要带路径：盒子上的库散在 /opt/reader、/opt/desktop、/opt/keybord，
-- 且 cjson.so 只在 /opt/reader/lib/lua/5.1（系统 luajit 的默认 cpath 里没有）。
M.LUA_PATH = "/opt/reader/?.lua;/opt/reader/lua/?.lua;/opt/desktop/?.lua;"
    .. "/opt/desktop/??/?.lua;/opt/keybord/?.lua;;"
M.LUA_CPATH = "/opt/reader/lib/lua/5.1/?.so;;"

local luajit_bin = nil
-- 盒子上的 luajit 有多份（系统 /usr/local/bin、阅读器自带 /opt/reader/bin），随便哪份都能跑
function M.luajit()
    if luajit_bin then return luajit_bin end
    for _, p in ipairs({ "/usr/local/bin/luajit", "/opt/reader/bin/luajit" }) do
        if ssh("test -x " .. shq(p) .. " && echo y"):find("y") then
            luajit_bin = p
            return p
        end
    end
    luajit_bin = "luajit" -- 退到 PATH；错了下面报「command not found」也能看懂
    return luajit_bin
end

local function lua_env()
    return string.format("LUA_PATH=%s LUA_CPATH=%s ", shq(M.LUA_PATH), shq(M.LUA_CPATH))
end

-- 在盒子上跑一段 lua（luajit -e），路径已就位，stdout 原样返回
function M.lua(code, timeout)
    return ssh(lua_env() .. shq(M.luajit()) .. " -e " .. shq(code), nil, timeout or 25)
end

-- 跑盒子上的 .lua 文件（argv 逐项按位置传，脚本自己解析）
function M.script(path, argv, timeout)
    local q = { shq(M.luajit()), shq(path) }
    for _, a in ipairs(argv or {}) do q[#q + 1] = shq(tostring(a)) end
    return ssh(table.concat(q, " "), nil, timeout or 40)
end

-- 阅读器 CLI：位置参数，输出一行 JSON（text 例外，是纯正文）
function M.reader_agent(argv, timeout)
    local q = { shq(M.READER_AGENT) }
    for _, a in ipairs(argv or {}) do q[#q + 1] = shq(tostring(a)) end
    return ssh(table.concat(q, " "), nil, timeout or 60)
end

-- 浏览器 CDP：url="-" 表示不动当前页（读/操作现有页面）；js="@shot" 截视口图到盒子上
-- （cdp_do.lua 的约定）。返回它自己的 log 全文：每行 [page]/[load]/[js]/[info]/[shot]。
function M.cdp(url, js, opts)
    opts = opts or {}
    local argv = { url or "-" }
    if js and js ~= "" then
        argv[2] = js
        argv[3] = tostring(M.CDP_PORT)
        if opts.shot then argv[4] = opts.shot end
    end
    local q = { shq(M.luajit()), shq(M.CDP) }
    for _, a in ipairs(argv) do q[#q + 1] = shq(tostring(a)) end
    return ssh(table.concat(q, " "), nil, opts.timeout or 40)
end

-- /json/list：有几个 page、各自 url/title（浏览器没开时这里最先看得出来）
function M.cdp_pages()
    local out = ssh(string.format("curl -s --max-time 4 http://127.0.0.1:%d/json/list", M.CDP_PORT), nil, 12)
    out = tostring(out or ""):gsub("%s+$", "")
    if out == "" then return nil, "CDP 端口没应答（chromium 没起 / 没开 --remote-debugging-port）" end
    local ok, v = pcall(cjson.decode, out)
    if not ok then return nil, "CDP 返回非 JSON: " .. out:sub(1, 200) end
    return v
end

-- 遥控守护（keybd）：cmd=state|apps|key|focus|reload|rescan|learn
function M.keybd(tbl, timeout)
    return M.json(M.KEYBD, tbl, timeout or 8)
end

-- ── 遥控三件套（home / left-right / ok）+ 打开桌面第 n 个 app ────────────────
-- 为什么要包成函数而不是让调用方自己拼 `cmd=key`：这三步在盒子上的语义都不字面，
-- 每一条都是踩出来的（/opt/desktop/main.lua、ui/grid.lua）：
--   HOME 不是「光标回第一项」：它先收掉前台外部 app（播放器/阅读器/浏览器/微信），
--        再回 cfg.home_dir —— 只有在桌面首页时才退化成 sel=1（main.lua:324 go_home）。
--        所以「在任何 app 里按 HOME 都回得到桌面」是靠 busy 分支实现的，
--        别指望 LEFT/RIGHT：busy 期间只有 HOME/BACK 放行，其余一律回 busy。
--   LEFT/RIGHT 是 sel±1 且**跨行不换行**（grid.lua:88 g:move），网格有 cols 列
--        （brief 会报 cols），所以「第 n 个」= HOME 之后 RIGHT 按 n-1 次；
--        UP/DOWN 是 sel±cols，越过末行会被夹到同列最后一行，不能拿来算 n。
--   OK 打开的可能是 app、也可能是目录（直接进去）——只有回读 brief 才知道发生了什么。
function M.brief(timeout)
    local r, err = M.desktop({ cmd = "brief" }, timeout or 8)
    if not r then return nil, "桌面没应答：" .. tostring(err) end
    if r.ok == false then return nil, "桌面拒绝：" .. tostring(r.error) end
    return r
end

-- ── 屏幕归谁：brief 回得好 ≠ 屏幕在桌面手里 ────────────────────────────────
-- 踩过（2026-12-10，实机）：桌面里点「俄罗斯方块」→ 按返回，launcher:stop 只
-- group_kill 了 sh 包装进程（alive(67076) 判据），真正的 luajit(tetris) 掉成
-- PPID=1 还攥着 DRM master；桌面 screen:resume() 抢不回 master，而
-- restore_display 失败时已经把 yielded 复位成 false，再发 view.restore 就走
-- 「already」分支直接早退。结果：屏幕冻在 tetris 最后一帧、桌面进程活着、屏幕上
-- 什么都没有，而 cmd=brief 照样回 {ok:true, dir=home:, 9 项} —— 自动化口全员假
-- 成功，只有内核知道真相。所以判「屏幕归谁」必须跑 shell，不能信 socket 应答：
--   /sys/kernel/debug/dri/0/clients 里 master=y 那行 = 谁攥着主 plane
--   /proc/<desktop>/fd 里的 dri 个数 = 桌面自己还持有输出没有
-- 判据：master 空且桌面 dri>0，或 master 就是桌面自己 → 才算屏幕在桌面手里。
-- （本插件有 exec 逃生口，但这条得包成函数：每次手写 awk/grep 才是幻觉来源。）
function M.screen(timeout)
    local cmd = 'm=$(awk \'NR>1 && $4=="y"{print $1" "$2}\' /sys/kernel/debug/dri/0/clients 2>/dev/null); '
        .. 'd=$(systemctl show -p MainPID --value desktop 2>/dev/null); '
        .. 'n=$(ls -l /proc/$d/fd 2>/dev/null | grep -c dri); '
        .. 'echo "master=${m:-none}"; echo "desktop=${d:-0}"; echo "dri=${n:-0}"'
    local out = tostring(ssh(cmd, nil, timeout or 8) or "")
    if out == "" then return nil, "读不到屏幕归属（ssh 不通？）" end
    local master, dpid, dri, got = "none", 0, 0, 0
    for k, v in out:gmatch("(%w+)=([^\r\n]*)") do
        if k == "master" then master, got = ((v ~= "" and v) or "none"), got + 1
        elseif k == "desktop" then dpid, got = tonumber(v) or 0, got + 1
        elseif k == "dri" then dri, got = tonumber(v) or 0, got + 1 end
    end
    -- 三行一个都没解析出来 = ssh 那层就挂了（权限/超时/主机不在），
    -- 别拿默认值往下判：那会把「连不上」说成「屏幕没人持有」（2026-12-10 实测踩到）。
    if got < 3 then
        return nil, "拿不到屏幕归属（ssh 不通或输出异常）：" .. out:sub(1, 160):gsub("%s+$", "")
    end
    -- desktop 拿不到 MainPID：服务名不对或桌面真的没起，此时「谁持有 master」不是重点
    if dpid == 0 then
        return { master = master, desktop = 0, dri = dri, ok = false,
            why = "desktop 服务没在跑（systemctl 拿不到 MainPID），屏幕不归桌面" }
    end
    local mcmd, mpid = master:match("^(%S+)%s+(%d+)$")
    mpid = tonumber(mpid)
    local s = { master = master, master_cmd = mcmd, master_pid = mpid,
        desktop = dpid, dri = dri, ok = true }
    if master == "none" then
        if dri <= 0 then
            s.ok = false
            s.why = "master 空、桌面 dri=0：屏幕没人持有（桌面 yielded 卡住，画不出来）"
        end
    elseif mpid ~= dpid then
        s.ok = false
        s.why = string.format("master 被 %s(%s) 占着，桌面 dri=%d", tostring(mcmd), tostring(mpid), dri)
    end
    return s
end

-- 把显示器要回来：只走「问桌面要」（view.restore，幂等、不杀任何进程）。
-- 要不回来时**不替你 restart desktop**——那会掐断正看的画面，得人点头，
-- 或者调用方自己 box{action="exec", cmd="systemctl restart desktop"}。
-- ── 让外部 app 自己走，别让桌面去 group_kill ────────────────────────────────
-- 踩过（2026-12-10，实机走完整回合）：进俄罗斯方块 → box home → 桌面 dri=0、
-- 屏幕冻在最后一帧（automation 照样回 ok，是假成功）。链路：
--   HOME 落在 busy 分支 → launcher:stop() → group_kill 按进程组只收掉 sh 包装
--   进程（launcher.lua:84），luajit(tetris) 掉成 PPID=1 继续攥 master →
--   launcher:open 收尾的 restore_display 抢不回 master → 失败分支把 yielded
--   复位成 false，而 win.ren 已被 suspend 销毁成 nil → 之后 view.restore 走
--   「没 yielded → already」早退、view.yield 走「没 renderer → error」，
--   两条 automation 通路互相锁死，只剩 systemctl restart desktop。
-- 所以回桌面前先看 master 归谁：被外部 app 占着就发 BACK 让它自己退（它自己
-- 会放 master，launcher:open 的收尾就能正常 resume），桌面接回屏幕再按 HOME。
function M.release_screen(opts, timeout)
    opts = opts or {}
    local s, err = M.screen(timeout)
    if not s then return nil, err end
    if s.ok then return { ok = true, already = true, before = s } end
    if s.master == "none" then
        -- 没人持 master：桌面自己卡在 yielded（就是上面那条死锁），没有 app 可退。
        -- 这时硬发 BACK 只会落到别的窗口上，直接报给调用方。
        return { ok = false, before = s, why = "master 空、桌面 dri=0：桌面自己卡住，没有 app 可退" }
    end
    if s.master_pid and s.master_pid == s.desktop then
        return { ok = false, before = s, why = "master 在桌面手里但 dri=0（奇怪状态，别乱发键）" }
    end
    local backs = math.max(1, math.floor(tonumber(opts.backs) or 6))
    for i = 1, backs do
        M.keybd({ cmd = "key", name = "BACK" }, 6)
        os.execute("sleep 1")
        local now = M.screen(timeout)
        if now and now.ok then
            return { ok = true, released = true, before = s, after = now, backs = i }
        end
    end
    local after = M.screen(timeout) or s
    return { ok = false, before = s, after = after, backs = backs,
        why = string.format("发了 %d 次 BACK，外部 app 还占着 master（它不认 BACK？）", backs) }
end

function M.fixscreen(timeout)
    local before, berr = M.screen(timeout)
    if not before then return nil, berr end
    if before.ok then return { ok = true, already = true, before = before } end
    -- 外部 app 占着 master 时 view.restore 必然抢不回来（resume 要 master），
    -- 先让它自己退；只有「master 空、桌面 yielded 卡住」才轮到 view.restore。
    local rel
    if before.master ~= "none" then
        rel = M.release_screen(nil, timeout)
        if rel and rel.ok then
            return { ok = true, fixed = true, via = "back", before = before, after = rel.after }
        end
    end
    M.desktop({ cmd = "click", id = "view.restore" }, timeout or 10)
    local after = M.screen(timeout)
    if after and after.ok then
        return { ok = true, fixed = true, via = "restore", before = before, after = after }
    end
    return { ok = false, before = before, after = after or before, back = rel and rel.why or nil }
end

-- 回桌面首页：外部 app 占着屏时**先让它自己退**，再按 HOME。
-- 顺序不能反（2026-12-10 实机）：HOME 一落到 busy 分支就走 launcher:stop()，
-- group_kill 收不掉 app 本体（孤儿继续持 master），桌面 resume 抢不回 → 死锁。
function M.home(opts, timeout)
    opts = opts or {}
    timeout = timeout or 10
    local rel, rerr = M.release_screen(opts, timeout)
    if not rel then return nil, "回桌面失败（读不到屏幕归属）：" .. tostring(rerr) end
    if not rel.ok then
        -- 外部 app 清不掉就别按 HOME：按了只会把桌面推进「yielded=false 且
        -- win.ren=nil」的死锁里，比现在更难救。宁可原样报错。
        return nil, "回桌面失败：" .. tostring(rel.why)
    end
    local r, err = M.desktop({ cmd = "key", name = "HOME" }, timeout)
    if not r then return nil, "HOME 发不出去：" .. tostring(err) end
    if r.ok == false then return nil, "HOME 被拒：" .. tostring(r.error) end
    r.released = rel.released or nil
    r.backs = rel.backs
    return r
end

M.MOVE_KEY = { left = "LEFT", right = "RIGHT", up = "UP", down = "DOWN" }

-- 按 n 次方向键；`changed == false` 说明已经到头（sel 没动），就别空转剩下的次数
function M.move(dir, n)
    local key = M.MOVE_KEY[tostring(dir or ""):lower()]
    if not key then
        return nil, "方向只认 left/right/up/down（给的是 " .. tostring(dir) .. "）"
    end
    n = math.max(1, math.floor(tonumber(n) or 1))
    local sent, stuck = 0, false
    for i = 1, n do
        local r, err = M.desktop({ cmd = "key", name = key }, 8)
        if not r then return nil, string.format("%s 第 %d 次发键失败：%s", key, i, tostring(err)) end
        if r.ok == false then return nil, string.format("%s 被拒：%s", key, tostring(r.error)) end
        sent = sent + 1
        if r.changed == false then stuck = true; break end
    end
    return { ok = true, key = key, sent = sent, asked = n, stuck = stuck }
end

-- 按 OK（打开光标那一条）
function M.ok(timeout)
    local r, err = M.desktop({ cmd = "key", name = "OK" }, timeout or 10)
    if not r then return nil, "OK 发不出去：" .. tostring(err) end
    if r.ok == false then return nil, "OK 被拒：" .. tostring(r.error) end
    return r
end

-- 打开桌面第 n 个图标：HOME（收掉前台 app → 首页 → sel=1）→ RIGHT×(n-1) → OK。
-- 每步都回读 brief 核对，不赌「按了就成」：
--   ① HOME 之后把光标用 LEFT×count 压到 1（go_home 本来就会 g:home，这里只是不依赖它）；
--   ② 挪完 selected 必须 == n，不等就不按 OK（数目不够/被夹住时盲按会打开错的东西）；
--   ③ OK 之后回读 brief，把「实际打开了什么」写进结果（app / 进了哪个目录 / 在开哪个文件）。
-- 返回 {n, name, kind, before, after, count}
function M.open_app(n)
    n = math.floor(tonumber(n) or 0)
    if n < 1 then return nil, "第 n 个 app 的 n 要从 1 起（给的是 " .. tostring(n) .. "）" end
    local _, herr = M.home()
    if herr then return nil, herr end
    local b, berr = M.brief()
    if not b then return nil, berr end
    local count = tonumber(b.count) or 0
    if count == 0 then return nil, "桌面首页是空的（dir=" .. tostring(b.dir) .. "）" end
    if n > count then
        return nil, string.format("桌面首页只有 %d 项，没有第 %d 个（dir=%s）", count, n, tostring(b.dir))
    end
    -- 压到第一项：到不了头就走满 count 次，省一次分支
    local _, lerr = M.move("left", count)
    if lerr then return nil, lerr end
    if n > 1 then
        local _, rerr = M.move("right", n - 1)
        if rerr then return nil, rerr end
    end
    local sel, serr = M.brief()
    if not sel then return nil, serr end
    local pos = tonumber(sel.selected or sel.pos) or 0
    if pos ~= n then
        return nil, string.format("光标停在第 %d 项（要第 %d 项，共 %d 项，cols=%s）——没按 OK，免得打开错的东西",
            pos, n, count, tostring(sel.cols or "?"))
    end
    local _, oerr = M.ok()
    if oerr then return nil, oerr end
    local after = M.brief() or {}
    return {
        n = n, count = count, dir = sel.dir,
        name = sel.sel, kind = sel.sel_kind, cols = sel.cols,
        after = after, app = after.app, file = after.file,
        entered = (after.dir and sel.dir and after.dir ~= sel.dir) and after.dir or nil,
    }
end

-- scp 拉回一个盒子上的文件（截图/PDF 都走这条）
-- 本地父目录不存在时 scp 会静默什么都不写，所以先 mkdir -p（踩过：out=/tmp/boxt/bb.png 静默失败）
function M.pull(remote, local_path)
    local dir = local_path:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then os.execute("mkdir -p " .. shq(dir) .. " 2>/dev/null") end
    local cmd = string.format("timeout 25 scp -q %s %s %s 2>&1 < /dev/null",
        M.ssh_opts, shq(M.target .. ":" .. remote), shq(local_path))
    local p = io.popen(cmd, "r")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    local f = io.open(local_path, "rb")
    if not f then return nil, "scp 拉回失败: " .. tostring(out):sub(1, 200) end
    local sz = f:seek("end")
    f:close()
    if not sz or sz == 0 then return nil, "拉回 0 字节: " .. tostring(out):sub(1, 200) end
    return local_path, sz
end

-- 截图（旧路）：app.capture 在盒子上出图，再 scp 拉回本机。
-- 只留作 grabplane 不在时的退路：它要求盒子上有 app 应答 automation socket，
-- 屏上没应用（或应用卡住）就截不到。
function M.capture_app(app, remote, local_path)
    remote = remote or "/tmp/lite-box-shot.png"
    local r, err
    if app == "reader" then
        r, err = M.reader({ cmd = "call", fn = "capture", args = { path = remote } })
    else
        r, err = M.desktop({ cmd = "call", fn = "app.capture", args = { path = remote } })
    end
    if not r then return nil, tostring(err) end
    if r.ok == false then return nil, tostring(r.error) end
    local p, perr = M.pull(remote, local_path)
    if not p then return nil, perr end
    return p
end

-- 截图（主路）：grabplane 直读 KMS plane，落盘即 PNG。
--
-- 为什么不用 app.capture：那条要盒子上有 app 应答 socket；grabplane 只认 DRM，
-- 没有 X / 没有 Wayland / 没有合成器也能出图（盒子就是纯 tty：
-- XDG_SESSION_TYPE=tty，/tmp/.X11-unix 空，grim 报 failed to create display）。
-- 为什么不用 /dev/fb0：KMS 直出的应用（mpv 等）不更新 fbdev，读出来是均匀纯色
-- （实测 YMIN=YMAX=YAVG=225、SATMAX=3，看着像"截图成功"其实全空）。
--
-- 新版 grabplane 自己拼 PNG（源码 ~/kernel/tools/chrome3/grabplane.c：compress2
-- 一次就落盘），所以这里**不再过 ffmpeg**：旧路要先吐 /tmp/plane.raw 再转，纯属
-- 多一次全画幅拷贝 + 一个外部依赖。
-- 用法 `grabplane [card] [out.png|out.raw]`：第二个参数就是输出路径，按扩展名定格式，
-- 所以截图路径可以直接传给盒子，不必再写死在 /tmp/plane.raw。
-- 认正式名而不是某个临时名（曾短暂叫 grabplane-new）：装机换的就是这个名字，
-- 指着 new 的话它一被清掉，截图会静默退回 socket 路。
M.GRABPLANE = os.getenv("LITE_BOX_GRABPLANE") or "/opt/drm/grabplane-aarch64"

local function capture_grabplane(png, local_path)
    -- 第一行先探在不在：不在就是"这盒子没装"，交给 M.capture 退回 socket 路，
    -- 别把"没装"和"截失败"混成一个错误（排错时这俩结论完全不同）。
    local script = table.concat({
        "set -e",
        "if [ ! -x " .. shq(M.GRABPLANE) .. " ]; then echo __NO_GRABPLANE__; exit 0; fi",
        "rm -f " .. shq(png),
        "o=$(" .. shq(M.GRABPLANE) .. " /dev/dri/card0 " .. shq(png) .. " 2>&1) || { printf '%s\\n' \"$o\"; exit 1; }",
        "printf '%s\\n' \"$o\"",
        -- PNG 魔数验收：不认这个就没法 read，等于没截到（比看文件大小靠谱，
        -- 纯色画面也能压得很小，但字节头一定是 89504e47）
        "m=$(od -An -tx1 -N4 " .. shq(png) .. " 2>/dev/null | tr -d ' \\n' || true)",
        "if [ \"$m\" != 89504e47 ]; then echo 'grabplane: 没写出 PNG（这版可能只吐 raw）'; exit 2; fi",
        "echo PNG_OK",
    }, "; ")
    local out = ssh(script, nil, 60) or ""
    if out:find("__NO_GRABPLANE__", 1, true) then return nil, "missing" end
    if out:find("PNG_OK", 1, true) then return M.pull(png, local_path) end
    return nil, out:gsub("%s+$", "")
end

-- 主路 0：盒子自带的 /root/shot.sh —— 它自己按「屏幕现在归谁」分档
-- （desktop 在跑 → app.capture；没人占屏 → grabplane；外部 app 持 master → 报错+列持有者）。
-- 为什么让脚本自己挑，而不是我们在这边挑：master 归属是**运行时**信息，只有盒子当场知道；
-- 这边先猜 grabplane 就会踩 EACCES —— 实测 desktop 交出显示器时 grabplane 抢不到 master，
-- 而 shot.sh 那档会先问 desktop 要图，照样成功（旧实现此时直接假失败）。
-- 判据只能是退出码 + PNG 魔数：shot.sh 成功时 stderr 也会打「desktop 已交出显示器…」，
-- 那行看着像失败，其实是它从中档退到后档的过程话。
M.SHOT_SH = os.getenv("LITE_BOX_SHOT_SH") or "/root/shot.sh"

local function capture_shotsh(png, local_path)
    local script = table.concat({
        "set -e",
        "if [ ! -x " .. shq(M.SHOT_SH) .. " ]; then echo __NO_SHOTSH__; exit 0; fi",
        "rm -f " .. shq(png),
        "o=$(sh " .. shq(M.SHOT_SH) .. " " .. shq(png) .. " 2>&1) || { printf '%s\\n' \"$o\"; exit 1; }",
        "printf '%s\\n' \"$o\"",
        "m=$(od -An -tx1 -N4 " .. shq(png) .. " 2>/dev/null | tr -d ' \\n' || true)",
        "if [ \"$m\" != 89504e47 ]; then echo 'shot.sh: 没写出 PNG'; exit 2; fi",
        "echo PNG_OK",
    }, "; ")
    local out = ssh(script, nil, 60) or ""
    if out:find("__NO_SHOTSH__", 1, true) then return nil, "missing" end
    if out:find("PNG_OK", 1, true) then return M.pull(png, local_path) end
    return nil, out:gsub("%s+$", "")
end

-- 缩图：read 看图按**像素面积**计 token，盒子原图 2560x1440（~570KB）等于白烧。
-- 只缩本机拉回来的那份（盒子上的原图不动，它可能还要给人看）。
-- 缩不了不算失败：保留原图并说明，别让一次 resize 把截图弄丢。
M.SHOT_WIDTH = tonumber(os.getenv("LITE_BOX_SHOT_WIDTH") or 1100)

local function png_dims(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local hdr = f:read(33) or ""
    f:close()
    if #hdr < 24 then return nil end
    local w, h = 0, 0
    for i = 17, 20 do w = w * 256 + hdr:byte(i) end
    for i = 21, 24 do h = h * 256 + hdr:byte(i) end
    if w <= 0 or h <= 0 then return nil end
    return w, h
end

function M.shrink(path, width)
    local w = tonumber(width)
    if w == nil then w = M.SHOT_WIDTH end
    if not w or w <= 0 then return path, nil end -- 0 = 不缩（要原图时给 0）
    local mod
    local ok, m = pcall(require, "ffi.image")
    if ok and type(m) == "table" and m.available and m.available() then mod = m end
    if not mod then return path, "liblite_image 不可用，保留原图" end
    local before_w, before_h = png_dims(path)
    if before_w and before_w <= w then
        return path, string.format("%dx%d 已不宽于 %d，未缩", before_w, before_h, w)
    end
    local tmp = path:gsub("%.png$", "") .. ".small.png"
    local sok, serr = mod.resize(path, tmp, w, 0, false)
    if not sok then
        os.remove(tmp)
        return path, "缩放失败：" .. tostring(serr)
    end
    os.remove(path)
    os.rename(tmp, path)
    local aw, ah = png_dims(path)
    return path, string.format("%sx%s → %sx%s", tostring(before_w or "?"), tostring(before_h or "?"),
        tostring(aw or "?"), tostring(ah or "?"))
end

-- 截图优先级：shot.sh（分档最全）→ grabplane（自读 KMS plane）→ app socket（保旧行为）。
-- 顺序本身就是判据：README/AGENTS 里那条「别先猜 grabplane」说的就是这。
function M.capture(app, remote, local_path)
    local png = remote or "/tmp/lite-box-shot.png"
    local p, err = capture_shotsh(png, local_path)
    if p then return p end
    local shot_err = err
    local p2, err2 = capture_grabplane(png, local_path)
    if p2 then return p2 end
    if shot_err == "missing" and err2 == "missing" then
        return M.capture_app(app, remote, local_path)
    end
    if err2 ~= "missing" then return nil, "grabplane 截图失败：" .. tostring(err2) end
    return nil, "shot.sh 截图失败：" .. tostring(shot_err)
end

-- 用 /root/play.sh 起片（-d 后台）。路径可以是 NAS 上的 dav 路径，不落地直连播。
function M.movie(path, from, secs)
    local args = { "/root/play.sh", "-d", path }
    if from then args[#args + 1] = tostring(from) end
    if secs then args[#args + 1] = tostring(secs) end
    local q = {}
    for _, a in ipairs(args) do q[#q + 1] = shq(a) end
    return ssh("setsid nohup " .. table.concat(q, " ") .. " >/tmp/play-launch.log 2>&1 & sleep 1; tail -5 /tmp/play-launch.log")
end

return M
