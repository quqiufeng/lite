-- helper/box.lua — 盒子（x96src）遥控：看电视 / 看电影 / 看书
--
-- 不需要遥控器、不需要开电视、不需要碰 framebuffer：盒子上的桌面/阅读器/播放器
-- 各自开 Unix socket，本插件 ssh 过去发一行命令收一行 JSON（见 helper/lib/box.lua）。
--
-- 典型用法：
--   box{action="state"}                       # 盒子屏幕上现在是什么
--   box{action="key", name="nav.right"}       # 发键给桌面
--   box{action="select", name="星际穿越"}      # 按名字选中（不用记序号）
--   box{action="shot"}                        # 截图拉回本机，返回路径可直接 read
--   box{action="reader", cmd="open", path="/root/书.epub"}
--   box{action="book", cmd="text"}            # 当前页正文（走盒子上的 reader-agent）
--   box{action="book", cmd="read", n=5}       # 连读 5 页（JSON）
--   box{action="browser", cmd="open", url="https://news.ycombinator.com"}
--   box{action="browser", cmd="js", js="document.title"}
--   box{action="browser", cmd="shot"}          # 网页视口截图拉回本机
--   box{action="browser", cmd="pages"}         # 有几个 page / 各自 url
--   box{action="keybd", cmd="state"}           # 遥控守护现在把键派给谁
--   box{action="call", fn="reader.next"}       # 桌面白名单里的 call 原语
--   box{action="movie", path="dav:/sata11-…/片.mkv"}
--   box{action="play", cmd="pause"}
--
-- 三条链各走各的壳（都已在盒子上封装好，本插件只负责 ssh 到位 + 传参）：
--   reader-agent → /opt/reader/tools/reader-agent（自带 LUA_CPATH，cjson 在 /opt/reader/lib）
--   浏览器       → /root/cdp/cdp_do.lua（零依赖 CDP 执行器，端口 9222）
--   遥控键       → /tmp/keybd.sock（一行 JSON 一问一答）
--
-- ── socket 是 app 自己开的，本插件只是客户端（2026-12-10 实测确认）─────────────
-- 每个 socket 的生命周期 = 那个 app 进程的生命周期：app 起来才 listen，进程退出就没了。
--   /tmp/desktop-automation.sock       桌面 app，常驻 → 基本一直在
--   /tmp/native-reader-automation.sock 阅读器 → /opt/reader/box-launch.sh:6
--   /tmp/play.sock                     播放器 → /opt/player/play.sh:50
--                                      （SOCK=${SOCK:-/tmp/play.sock}，随进程消失）
--
-- 所以「先起 app、再发控制命令」，反过来必然失败：
--   box{action="play", cmd="pause"}   没在播 → __SOCKERR__ connect
--   box{action="reader"}              阅读器没起 → __SOCKERR__ connect
-- `__SOCKERR__ connect` 一律读作「这个 app 现在没跑」，不是「转发层坏了」、也不是
-- 「socket 死了」——早前就把 socat 缺失误读成 socket 已死，别再犯。
--
-- 谁来起 app（这两个才是启动器，其余都是对已跑 app 的控制）：
--   播放器 ← box{action="movie", path="…"}   （起片即起播放器，盒子屏幕上可见、会占全屏）
--   阅读器 ← box{action="book", cmd="open", path="…"}
-- 不要为了「让 play 有东西可控制」去偷偷起播放器：那是会占满 2560×1440 屏的可见副作用，
-- 得是用户明确要的，不能当副作用顺手做。
--
-- 判据（automation.lua）：外部 app（阅读器/播放器）占屏时 busy=true，此时只有
-- 「返回」还能用，其余会回 busy —— 先收掉它再操作桌面。

local function lib(env)
    local dir = (env and env.helper_dir) and (env.helper_dir .. "/lib") or "helper/lib"
    local path = dir .. "/box.lua"
    local f, e = loadfile(path)
    if not f then error("box: cannot load " .. path .. ": " .. tostring(e)) end
    return f()
end

-- 电视前置检查：**默认不开**，只有显式 args.tv=true 才做（默认关是踩过坑改的）。
--
-- 原来的写法是「每个 action 前先 sdb.ensure：开 Sony 电视 + 切 HDMI2」，前提是
-- 「盒子画面走 HDMI2 进那台电视」。2026-12-10 用 EDID 验了，前提是错的：
--   盒子 x96x3 的 card0-HDMI-A-1 EDID manufacturer = 09d1 → BNQ(BenQ) 显示器；
--   那台 Sony(192.168.1.110) 屏态 Asleep、输入源「非HDMI」，盒子画面根本不过去。
-- 于是每次 box state/key 都把客厅电视点亮一次，纯属白烧，还把「看一眼」拖成
-- 「等电视醒」。电视只在人要真在那块屏上看东西时才需要，那是显式请求，不该是默认。
--
-- 保留能力但降级成 opt-in：args.tv=true → sdb.ensure（开电视/切 HDMI2），
-- 失败只 WARN 不拦动作（键该发，盒子照跑）；args.tv_port 仍可指定口。
local function tv_gate(args, env)
    if args.no_tv_check or not args.tv then return nil end
    local dir = (env and env.helper_dir) and (env.helper_dir .. "/lib") or "helper/lib"
    local f, e = loadfile(dir .. "/sdb.lua")
    if not f then return "sdb 库载入失败：" .. tostring(e) end
    local ok, S = pcall(f)
    if not ok then return "sdb 库报错：" .. tostring(S) end
    local gok, rep, changed = S.ensure{ port = tonumber(args.tv_port) or S.want_port }
    if not gok then
        local why = tostring(rep):gsub("^电视没就绪：", "")
        -- 电视没开成不再是硬门槛：动作照做，说清画面在哪看
        return nil, "注：电视没开成（" .. why .. "），动作照发，画面请看盒子自己的显示器。\n"
    end
    if changed and #changed > 0 then
        return nil, "电视：" .. table.concat(changed, "、") .. " → HDMI" .. tostring(rep.port) .. "\n"
    end
    return nil, nil
end

-- 键名两套写法，别混用（白名单在 /opt/desktop/main.lua:CAPS）：
--   key  —— 裸大写名 RIGHT/OK/BACK（caps.keys 查的就是大写，nav.ok 会变成 NAV.OK 被拒）
--   click —— 小写 id  nav.ok / select.<条目> / open.<条目>（caps.click 是正则）
local KEYS = "RIGHT LEFT UP DOWN PAGEUP PAGEDOWN HOME END OK BACK MENU REFRESH ROOTS"
local KEY_ALIAS = { ENTER = "OK", RETURN = "BACK", ESC = "BACK", ESCAPE = "BACK", UP_DIR = "BACK" }
local KEY_OK = {}
for w in KEYS:gmatch("%S+") do KEY_OK[w] = true end
for k in pairs(KEY_ALIAS) do KEY_OK[k] = true end

-- "nav.right" / "right" / "RIGHT" 都收，统一成裸大写名
local function norm_key(name)
    local s = tostring(name or ""):upper():gsub("^NAV[._]", ""):gsub("^KEY[._]", "")
    return KEY_ALIAS[s] or s
end

local function yn(v)
    if v == nil then return "?" end
    return v and "是" or "否"
end

local function fmt_ms(ms)
    if not ms then return nil end
    local s = math.floor(tonumber(ms) / 1000)
    return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

local function encode(v)
    local ok, s = pcall(require("cjson").encode, v)
    return ok and s or tostring(v)
end

-- cdp_do.lua 的日志一行一类：[page]/[load]/[js]/[info]/[shot]。取最后一条同类即可
-- （同一类可能打两次：截图的 [page] 与导航的 [page]）。
local function last_line(out, tag)
    local val
    for line in tostring(out or ""):gmatch("[^\r\n]+") do
        local v = line:match("^%[" .. tag .. "%]%s*(.*)$")
        if v then val = v end
    end
    return val
end

-- 有 [js]/[info] 就只回那一块（窄屏友好）；出错把整份 log 原样给，里面有 [js:err]/ERROR。
-- 注意 js 结果可能是**多行**（innerText），所以不能用「取最后一条 [js] 行」那种写法：
-- 从标记处取到 [done] 之前，否则正文只剩第一行（踩过：YouTube 正文只回了 "HK"）。
local function block_after(out, tag)
    out = tostring(out or "")
    local s = out:find("%[" .. tag .. "%]%s*")
    if not s then return nil end
    local body = out:sub(s):gsub("^%[[^%]]+%]%s*", "")
    body = body:gsub("\n%[done%].*$", "")
    body = body:gsub("%s+$", "")
    if body == "" then return nil end
    return body
end

local function format_cdp(out)
    local v = block_after(out, "js") or block_after(out, "info")
    if v then return v end
    out = tostring(out or ""):gsub("%s+$", "")
    if out == "" then return "CDP 无输出（chromium 起了吗？box{action=\"browser\",cmd=\"pages\"}）" end
    return out
end

-- 拉回 + 缩图，三个截图落点（shot / browser shot / book capture）共用一处：
-- 分开写必然有一条忘了缩，然后「为什么同一张图有时 570KB 有时 200KB」。
-- 返回 local_path, note；note 是给人看的一句（缩放前后尺寸或没缩的原因）。
local function pull_and_shrink(B, remote, local_path, width)
    local p, sz = B.pull(remote, local_path)
    if not p then return nil, sz end
    local _, note = B.shrink(p, width)
    local f = io.open(p, "rb")
    local bytes = 0
    if f then bytes = f:seek("end") or 0; f:close() end
    local parts = { string.format("%d 字节", bytes > 0 and bytes or (tonumber(sz) or 0)) }
    if note then parts[#parts + 1] = note end
    return p, table.concat(parts, "，")
end

local ACTIONS = {}

-- 本机网段 + 由它拼出来的盒子/电视地址。盒子/电视都是 DHCP，换网段时先跑这个看
-- 「现在拼成了什么」，比猜「是不是盒子没起」快（ping 不通先怀疑地址，再怀疑 app）。
ACTIONS.net = function(B, args, env)
    local dir = (env and env.helper_dir) and (env.helper_dir .. "/lib") or "helper/lib"
    local f = loadfile(dir .. "/lanip.lua")
    local lanip = f and select(2, pcall(f))
    if type(lanip) ~= "table" then return "lanip.lua 载入失败，看 " .. dir .. "/lanip.lua" end
    local sip = loadfile(dir .. "/sdb.lua")
    local S = sip and select(2, pcall(sip))
    local tv_last = (type(S) == "table" and S.TV_LAST) or 110
    local box_last = B.BOX_LAST or 125
    return lanip.info({
        { name = "盒子", last = box_last, fallback = "x96x3" },
        { name = "电视", last = tv_last,  fallback = "192.168.1.110:5555" },
    }) .. "\n实际用：" .. tostring(B.host) .. "（盒子）／" .. tostring(type(S) == "table" and S.host or "?") .. "（电视）"
        .. "\n（覆盖：LITE_LAN_IP / LITE_BOX_HOST / LITE_BOX_LAST / LITE_TV_HOST / LITE_TV_LAST）"
end

-- 一句话说清「屏幕上是什么」，给微信这种窄屏看
ACTIONS.state = function(B)
    local r, err = B.desktop({ cmd = "brief" }, 6)
    if not r then return "桌面没应答：" .. tostring(err) end
    if r.ok == false then return "桌面拒绝：" .. tostring(r.error) end
    local out = {}
    local where = r.dir or "?"
    out[#out + 1] = string.format("前台 app：%s", tostring(r.app or "desktop"))
    out[#out + 1] = string.format("位置：%s（%s 项，光标第 %s）",
        where, tostring(r.count or "?"), tostring(r.pos or r.selected or "?"))
    if r.sel then
        local kind = r.sel_kind == "dir" and "目录" or (r.sel_kind or "?")
        out[#out + 1] = string.format("光标：%s [%s] %s", tostring(r.sel), kind, tostring(r.sel_size or ""))
    end
    if r.file and r.file ~= r.sel then
        out[#out + 1] = "在开：" .. tostring(r.file)
    end
    if r.media_pos or r.media_dur then
        out[#out + 1] = string.format("播放进度：%s / %s",
            fmt_ms(r.media_pos) or "?", fmt_ms(r.media_dur) or "?")
    end
    if r.book_page then
        out[#out + 1] = string.format("书页：%s / %s", tostring(r.book_page), tostring(r.book_pages or "?"))
    end
    out[#out + 1] = string.format("可用：阅读器=%s 播放器=%s 预览=%s",
        yn(r.reader), yn(r.player), yn(r.preview))
    return table.concat(out, "\n")
end

-- 完整 state（嵌套，给排错用）
ACTIONS.full = function(B)
    local r, err = B.desktop({ cmd = "state" }, 6)
    if not r then return "桌面没应答：" .. tostring(err) end
    local ok, enc = pcall(require("cjson").encode, r.state or r)
    return ok and enc or "state 解码失败"
end

-- 可用动作清单（光标落在不同条目上 select.* 会变）
ACTIONS.list = function(B)
    local r, err = B.desktop({ cmd = "list" }, 6)
    if not r then return "桌面没应答：" .. tostring(err) end
    local a = r.actions or {}
    local nav, sel = {}, {}
    for _, v in ipairs(a) do
        if tostring(v):match("^select%.") then sel[#sel + 1] = v
        else nav[#nav + 1] = v end
    end
    return "导航键：\n  " .. table.concat(nav, "  ")
        .. string.format("\nselect.* 共 %d 个（按名字选中请用 action=select，别手写）", #sel)
end

ACTIONS.key = function(B, args)
    local name = norm_key(args.name)
    if name == "" then return "key 需要 name（" .. KEYS .. "）" end
    if not KEY_OK[name] then
        return "不认识的键 " .. name .. "；可用：" .. KEYS .. "（enter/esc 这类别名会映射成 OK/BACK）"
    end
    local r, err = B.desktop({ cmd = "key", name = name }, 8)
    if not r then return "发键失败：" .. tostring(err) end
    if r.ok == false then return "被拒：" .. tostring(r.error) end
    -- changed 来自盒子自己算的状态指纹：比「发完就当成功」可信
    local moved = r.changed == true and "状态已变"
        or (r.changed == false and "状态没变（到头了？）" or "")
    return "已发 " .. name .. (moved ~= "" and (" · " .. moved) or "")
end

ACTIONS.click = function(B, args)
    local r, err = B.desktop({ cmd = "click", id = args.id }, 8)
    if not r then return "点击失败：" .. tostring(err) end
    if r.ok == false then return "被拒：" .. tostring(r.error) end
    return "已点击 " .. tostring(args.id)
end

-- 按名字选中：省掉「先 list 再抄 id」那一步
ACTIONS.select = function(B, args)
    local name = tostring(args.name or "")
    if name == "" then return "select 需要 name" end
    local r, err = B.desktop({ cmd = "click", id = "select." .. name }, 8)
    if not r then return "选中失败：" .. tostring(err) end
    if r.ok == false then return "选中被拒：" .. tostring(r.error) .. "（名字要和 list 里 select.* 完全一致）" end
    return "已选中 " .. name .. "（再 nav.ok 才是打开）"
end

-- ── 遥控三件套 + 打开桌面第 n 个 app ────────────────────────────────────────
-- 语义细节全在 helper/lib/box.lua:home/move/ok/open_app 上方的注释里（HOME 会收掉
-- 前台 app、RIGHT 不跨行、OK 可能打开目录）。这里只负责把 brief 回读变成人话。

local function fmt_brief(b)
    if not b then return nil end
    local kind = (b.sel_kind == "dir" and " [目录]") or (b.sel_kind and (" [" .. b.sel_kind .. "]")) or ""
    return string.format("%s（%s 项，光标第 %s，%s 列）光标：%s%s",
        tostring(b.dir or "?"), tostring(b.count or "?"), tostring(b.selected or b.pos or "?"),
        tostring(b.cols or "?"), tostring(b.sel or "?"), kind)
end

-- 屏幕归属那行：brief 说「桌面以为自己在哪」，这行说「屏幕实际归谁」。
-- 两句话都可能为真而屏幕是黑的（外部 app 孤儿化攥着 master），所以只要
-- 结果里涉及「按了键/开了 app」，就把这行附在末尾，别让人从假成功里猜。
local function fmt_screen(s)
    if not s then return "屏幕：读不到归属" end
    if s.ok then
        return string.format("屏幕：桌面持有（master=%s，桌面 dri=%d）",
            tostring(s.master), tonumber(s.dri) or 0)
    end
    return "屏幕：**不在桌面手里** —— " .. tostring(s.why)
        .. "（画面是冻住的；box{action=\"screen\", fix=true} 试着要回来，"
        .. "不行就得 systemctl restart desktop，那会掐断画面，别替人做主）"
end

-- 屏幕归谁（异常就自愈一次）。fix=true 才动手；默认只报，不替人 restart 桌面。
ACTIONS.screen = function(B, args)
    if args.fix then
        local r, err = B.fixscreen(args.timeout or 12)
        if not r then return "要显示器失败：" .. tostring(err) end
        if r.already then return fmt_screen(r.before) end
        if r.fixed then return fmt_screen(r.after) .. "\n（view.restore 已把显示器要回来了）" end
        return fmt_screen(r.after) .. "\n（view.restore 没要回来：桌面 yielded 已复位，只能 restart desktop）"
    end
    local s, err = B.screen(args.timeout or 8)
    if not s then return "读不到屏幕归属：" .. tostring(err) end
    return fmt_screen(s) .. string.format("\nmaster=%s desktop=%s dri=%d",
        tostring(s.master), tostring(s.desktop), tonumber(s.dri) or 0)
end

-- HOME 之后必须回读屏幕归属：外部 app 孤儿化占着 master 时，桌面照样回
-- {ok:true, dir=home:}，只报「已回桌面首页」就是假成功（2026-12-10 踩过）。
ACTIONS.home = function(B, args)
    local r, err = B.home({ backs = args.backs }, args.timeout or 20)
    if not r then return err end
    local head = "已按 HOME 回桌面首页"
    if r.released then
        head = head .. string.format("（先发了 %d 次 BACK 让外部 app 自己退，master 已释放）", r.backs or 1)
    end
    local b, berr = B.brief()
    if not b then return head .. "；但回读状态失败：" .. tostring(berr) end
    return head .. "\n" .. fmt_brief(b) .. "\n" .. fmt_screen(B.screen())
end

ACTIONS.move = function(B, args)
    local dir = args.name or "right"
    local r, err = B.move(dir, args.n or args.delta or 1)
    if not r then return err end
    local head = string.format("已发 %s ×%d（要 %d）", r.key, r.sent, r.asked)
    if r.stuck then head = head .. "，中途到头（changed=false）不再空转" end
    local b = B.brief()
    if not b then return head .. "；回读状态失败（接着按可能已经在猜了）" end
    return head .. "\n" .. fmt_brief(b)
end

ACTIONS.ok = function(B, args)
    local _, err = B.ok(args.timeout or 10)
    if err then return err end
    local b = B.brief()
    if not b then return "已按 OK；回读状态失败，开没开成得自己 shot 看" end
    local out = "已按 OK\n" .. fmt_brief(b)
    out = out .. string.format("\n前台 app：%s", tostring(b.app or "desktop"))
    if b.file and b.file ~= b.sel then out = out .. "，在开 " .. tostring(b.file) end
    return out .. "\n" .. fmt_screen(B.screen())
end

-- 打开桌面第 n 个 app（默认第 1 个）。判据不看「按没按」，看三个回读点：
-- HOME 后光标回 1、挪完 selected==n、OK 后 app/目录真的变了。
ACTIONS.app = function(B, args)
    local r, err = B.open_app(args.n or args.idx or 1)
    if not r then return err end
    local out = string.format("桌面第 %d 项（共 %d 项）= %s%s：已按 OK",
        r.n, r.count, tostring(r.name or "?"), (r.kind == "dir" and " [目录]") or "")
    local a = r.after or {}
    if r.entered then
        out = out .. "\n进了目录：" .. tostring(r.entered)
    elseif a.app and a.app ~= "desktop" then
        out = out .. "\n前台 app：" .. tostring(a.app)
        if a.file and a.file ~= a.sel then out = out .. "，在开 " .. tostring(a.file) end
    else
        out = out .. "\n前台还是 desktop（这一项可能只是文件/没起来，要确认就 shot）"
        local fb = fmt_brief(a)
        if fb then out = out .. "\n" .. fb end
    end
    return out .. "\n" .. fmt_screen(B.screen())
end

-- 截图 + 拉回本机，返回本地路径（图片可直接 read）
-- 走 DRM plane（grabplane）截全屏，不依赖盒子上有 app 应答 socket。
ACTIONS.shot = function(B, args, env)
    local out = args.out
    if not out or out == "" then
        -- 默认落 ~（不是 /tmp）：截出来就是给人看/给别的工具用的，别放会被清的目录
        local home = os.getenv("HOME") or os.getenv("TMPDIR") or "/tmp"
        out = string.format("%s/box-shot-%s.png", home, os.date("%Y%m%d-%H%M%S"))
    end
    local app = args.app or "desktop"
    local p, err = B.capture(app, nil, out)
    if not p then return "截图失败：" .. tostring(err) end
    -- 缩在本机拉回之后：盒子原图 2560x1440，read 看图按像素面积计 token。
    -- width=0 保留原图（要看清小字时用），缺省走 LITE_BOX_SHOT_WIDTH(1100)。
    local _, note = B.shrink(p, args.width)
    local f = io.open(p, "rb")
    local bytes = 0
    if f then bytes = f:seek("end") or 0; f:close() end
    local head = string.format("截图 -> %s（%d 字节", p, bytes)
    if note then head = head .. "，" .. note end
    return head .. "；read 这个路径看图）"
end

-- 控制已在跑的阅读器（socket 由 /opt/reader/box-launch.sh:6 建，阅读器退了就没）。
-- 阅读器没起时这里只回「阅读器没应答」；要起它用 action="book", cmd="open"。
ACTIONS.reader = function(B, args)
    local cmd = args.cmd or "state"
    if cmd == "open" then
        if not args.path or args.path == "" then return "reader open 需要 path" end
        local r, err = B.reader({ cmd = "call", fn = "openBook", args = { path = args.path } }, 20)
        if not r then return "阅读器没应答：" .. tostring(err) end
        if r.ok == false then return "打开失败：" .. tostring(r.error) end
        return "已在阅读器打开 " .. args.path
    end
    local payload = { cmd = cmd }
    if args.id then payload.id = args.id end
    if args.fn then payload.fn = args.fn end
    if args.args then payload.args = args.args end
    local r, err = B.reader(payload, 10)
    if not r then return "阅读器没应答（没起？用 box{action=\"exec\",cmd=\"ls /opt/reader\"} 看）：" .. tostring(err) end
    local ok, enc = pcall(require("cjson").encode, r)
    return ok and enc or tostring(r)
end

-- 控制**已在播**的播放器（socket 由 play.sh:50 建，进程退了就没）。
-- 播放器没起时不要在这里 auto-start：起片请用 action="movie"（那是会占屏的可见副作用，
-- 得是用户要的，不能由一次 status 顺手带出来）。
ACTIONS.play = function(B, args)
    local cmd = args.cmd or "status"
    if args.seconds then cmd = cmd .. " " .. tostring(args.seconds) end
    if args.delta then cmd = cmd .. " " .. tostring(args.delta) end
    local r, err = B.player(cmd, 8)
    if not r then return "播放器没应答（没在播？）：" .. tostring(err) end
    local ok, enc = pcall(require("cjson").encode, r)
    return ok and enc or tostring(r)
end

ACTIONS.movie = function(B, args)
    if not args.path or args.path == "" then return "movie 需要 path（NAS 路径或盒子本地路径）" end
    local out = B.movie(args.path, args.from, args.seconds)
    return "已起片：" .. args.path .. "\n" .. tostring(out or ""):gsub("%s+$", "")
end

ACTIONS.exec = function(B, args)
    if not args.cmd or args.cmd == "" then return "exec 需要 cmd" end
    local out = B.exec(args.cmd, args.timeout or 20)
    out = tostring(out or ""):gsub("%s+$", "")
    if out == "" then return "(无输出)" end
    return out
end

-- 桌面白名单里的 call 原语（select 之类被 caps 拒掉的就走这条，id 由调用方给全）
ACTIONS.call = function(B, args)
    if not args.fn or args.fn == "" then return "call 需要 fn（如 reader.next / nav.back / select.星际穿越）" end
    local payload = args.args or {}
    local r, err = B.desktop({ cmd = "call", fn = args.fn, args = payload }, args.timeout or 15)
    if not r then return "桌面没应答：" .. tostring(err) end
    local ok, enc = pcall(require("cjson").encode, r)
    if not ok then return tostring(r) end
    return (r.ok == false) and ("call 被拒：" .. enc) or enc
end

-- 遥控守护（/tmp/keybd.sock）：看它现在把键派给谁、有哪些 app、强行 focus
-- 坑：socket 认 `name`（evdev 名 RIGHT/ENTER/BACK…），不认 `key`；写错字段它回
-- "unknown key: "（名字是空串），看着像键名不存在，其实是字段名不对。
local NAV_ALIAS = {
    ["nav.right"] = "RIGHT", ["nav.left"] = "LEFT", ["nav.up"] = "UP", ["nav.down"] = "DOWN",
    ["nav.ok"] = "OK", ["ok"] = "OK", ["back"] = "BACK", ["enter"] = "ENTER", ["menu"] = "MENU",
    ["home"] = "HOME", ["end"] = "END", ["pageup"] = "PAGEUP", ["pagedown"] = "PAGEDOWN",
    ["tab"] = "TAB", ["esc"] = "ESC", ["space"] = "SPACE", ["f5"] = "F5",
}
local function key_name(s)
    s = tostring(s or "")
    if s == "" then return "" end
    return NAV_ALIAS[s:lower()] or s:upper()
end

ACTIONS.keybd = function(B, args)
    local cmd = args.cmd or "state"
    local ok_cmd = { state = true, apps = true, key = true, focus = true, learn = true,
        reload = true, rescan = true, quit = true }
    if not ok_cmd[cmd] then return "keybd 不认 " .. tostring(cmd) .. "；可用: state|apps|key|focus|learn|reload|rescan|quit" end
    local payload = { cmd = cmd }
    if args.name then payload.name = key_name(args.name) end
    if args.id then payload.app = args.id end
    if args.delta then payload.delta = args.delta end
    -- learn 的开关是 on:true/false（arity 由 n 给：n=0 关，其余开）
    if cmd == "learn" then payload.on = (tonumber(args.n) ~= 0) end
    local r, err = B.keybd(payload, args.timeout or 8)
    if not r then return "遥控守护没应答（keybd 没起？）：" .. tostring(err) end
    local ok, enc = pcall(require("cjson").encode, r)
    return ok and enc or tostring(r)
end

-- 浏览器：走盒子上的 cdp_do.lua（CDP，端口默认 9222）
ACTIONS.browser = function(B, args)
    local cmd = args.cmd or "pages"
    if cmd == "pages" or cmd == "list" then
        local v, err = B.cdp_pages()
        if not v then return tostring(err) end
        if #v == 0 then return "CDP 通了但没有 page（浏览器没开窗？）" end
        local lines = { string.format("%d 个 page：", #v) }
        for i, p in ipairs(v) do
            lines[#lines + 1] = string.format("%d. %s — %s", i, tostring(p.url or "?"), tostring(p.title or ""))
        end
        return table.concat(lines, "\n")
    end
    if cmd == "open" or cmd == "nav" or cmd == "goto" then
        if not args.url or args.url == "" then return "browser open 需要 url" end
        local out = B.cdp(args.url, nil, { timeout = args.timeout or 45 })
        local page = last_line(out, "page")
        if not page then return format_cdp(out) end
        -- 导航完顺手问一句落到的 title/href（cdp_do 不给 js 时自己会打过）
        local info = last_line(out, "info")
        return info and (page .. "\n" .. info) or page
    end
    if cmd == "js" then
        if not args.js or args.js == "" then return "browser js 需要 js 表达式，如 document.title" end
        local out = B.cdp("-", args.js, { timeout = args.timeout or 30 })
        return format_cdp(out)
    end
    if cmd == "text" then
        local expr = args.js
            or "document.body.innerText.replace(/\\n{3,}/g,'\\n\\n').slice(0,4000)"
        local out = B.cdp("-", expr, { timeout = args.timeout or 35 })
        return format_cdp(out)
    end
    if cmd == "shot" then
        local remote = (args.path and args.path ~= "") and args.path or "/tmp/lite-box-web.png"
        local out = B.cdp("-", "@shot", { shot = remote, timeout = args.timeout or 45 })
        local line = last_line(out, "shot")
        if not line then return "截图失败：" .. format_cdp(out) end
        local stamp = os.date("%Y%m%d-%H%M%S")
        local local_path = (args.out and args.out ~= "") and args.out
            or (os.getenv("HOME") or "/tmp") .. "/box-web-" .. stamp .. ".png"
        local p, note = pull_and_shrink(B, remote, local_path, args.width)
        if not p then return "截图出了但拉回失败：" .. tostring(note) end
        return string.format("已截网页并拉回本机：%s（%s，可直接 read）", p, tostring(note))
    end
    return "browser 不认 " .. tostring(cmd) .. "；可用: pages|open|js|text|shot"
end

-- 阅读器正文通道：走盒子上的 reader-agent（它自带 LUA_CPATH，cjson 在 /opt/reader/lib）
-- 与 action=reader（native socket）差别：reader 是「点按键」，book 是「拿文本」。
local BOOK_ARGV = {
    ["state"] = {}, ["launch"] = {}, ["text"] = {}, ["toc"] = {}, ["bookmark"] = {},
    ["settings"] = {}, ["snapshot"] = {},
    ["open"] = { "path", "page" }, ["read"] = { "n" }, ["next"] = { "n" },
    ["goto"] = { "page" }, ["goto-chapter"] = { "chapter", "page" },
    ["toc.open"] = {}, ["toc.select"] = { "idx" }, ["toc.activate"] = { "idx" },
    ["settings.open"] = {}, ["settings.adjust"] = { "idx", "delta" },
    ["capture"] = { "path" },
}

ACTIONS.book = function(B, args)
    local cmd = args.cmd or "text"
    local fields = BOOK_ARGV[cmd]
    if not fields then
        local names = {}
        for k in pairs(BOOK_ARGV) do names[#names + 1] = k end
        table.sort(names)
        return "book 不认 " .. tostring(cmd) .. "；可用: " .. table.concat(names, "|")
    end
    local argv = { cmd }
    for _, f in ipairs(fields) do
        local v = args[f]
        if v ~= nil and v ~= "" then argv[#argv + 1] = tostring(v) end
    end
    local remote = (cmd == "capture")
        and ((args.path and args.path ~= "" and args.path) or "/tmp/lite-box-book.png") or nil
    if remote and argv[2] ~= remote then argv[2] = remote end
    local box_reply = B.reader_agent(argv, args.timeout or 60)
    local out = tostring(box_reply or ""):gsub("%s+$", "")
    if out == "" then return "reader-agent 没输出（阅读器没起？先 book cmd=state 或 action=reader cmd=ping）" end
    -- cmd=capture 就拉回本机（判据用 cmd，不是靠输出里出现 "capture"：
    -- reader-agent 的 capture 只回 {"path":…,"ok":true}，按输出找关键词永远拉不回来）
    -- path = 盒子上的落图路径，out = 本机路径；两者别混用（写反了会两边都不存在）
    if remote then
        local stamp = os.date("%Y%m%d-%H%M%S")
        local local_path = (args.out and args.out ~= "" and args.out)
            or ((os.getenv("HOME") or "/tmp") .. "/box-book-" .. stamp .. ".png")
        local p, note = pull_and_shrink(B, remote, local_path, args.width)
        if p then return string.format("%s\n已拉回本机：%s（%s）", out, p, tostring(note)) end
        return out .. "\n（拉回失败，盒子上的图在 " .. remote .. "；没出图就看 out 是不是写成了盒子路径）"
    end
    return out
end

local SCHEMA = {
    name = "box",
    description = "盒子（x96src）遥控：state 看屏幕上是什么 / key 发键(nav.right,nav.ok…) / select 按名字选中 "
        .. "/ shot 截图拉回本机 / reader 阅读器按键 / book 阅读器正文(toc/text/read/goto) / "
        .. "browser 浏览器 CDP(pages/open/js/text/shot) / play 播放器控制 / movie 起片 / keybd 遥控守护 / "
        .. "home 回桌面首页 / move 按左右键(跨行不换行) / ok 按 OK / app 打开桌面第 n 个 app / "
        .. "call 桌面 call 原语 / exec 逃生口。"
        .. "走盒子上现成的 automation socket 与已封装脚本（ssh 过去发一行收一行，luajit -e 带好 LUA_PATH），"
        .. "不用 xdotool 抓屏、不复刻协议。",
    parameters = {
        type = "object",
        properties = {
            action = {
                type = "string",
                enum = { "state", "full", "list", "key", "click", "select", "home", "move", "ok", "app",
                    "shot", "reader", "book", "browser", "play", "movie", "keybd", "call", "exec", "net",
                    "screen" },
                description = "要执行的动作（默认 state）",
            },
            name = { type = "string",
                description = "key: 键名；select: 条目名（与 list 里 select.* 一致）；"
                    .. "move: left/right（也认 up/down），默认 right；"
                    .. "keybd key: evdev 键名 RIGHT/LEFT/UP/DOWN/OK/ENTER/BACK/MENU…（nav.ok 这类别名也认）" },
            id = { type = "string", description = "click: action id，如 select.星际穿越 / nav.ok；keybd focus: app 名" },
            cmd = { type = "string",
                description = "reader: ping|list|state|click|call；book: state|open|text|read|next|goto|"
                    .. "goto-chapter|toc|toc.open|toc.select|toc.activate|settings|bookmark|capture|snapshot；"
                    .. "browser: pages|open|js|text|shot；play: status|pause|resume|toggle|mute|vol|seek|quit；"
                    .. "keybd: state|apps|key|focus|reload|rescan|learn；exec: 远端命令" },
            path = { type = "string", description = "reader/book open: 书路径；movie: 片路径（可 dav:/… NAS）；browser shot: 盒子上的落图路径" },
            url = { type = "string", description = "browser open: 要导航的网址" },
            js = { type = "string", description = "browser js: JS 表达式（如 document.title）；browser text: 可覆盖取正文表达式" },
            fn = { type = "string", description = "reader call / call: 函数名" },
            args = { type = "object", description = "reader call / call: 参数对象" },
            n = { type = "number",
                description = "book read/next: 页数，默认 1；move: 按几次，默认 1；app: 第几个 app（同 idx）" },
            page = { type = "number", description = "book open/goto/goto-chapter: 页码（从 1 起）" },
            chapter = { type = "number", description = "book goto-chapter: 第几章" },
            idx = { type = "number", description = "book toc.select/toc.activate/settings.adjust: 条目序号" },
            seconds = { type = "number", description = "play seek: 秒数；movie: 播放时长" },
            delta = { type = "number", description = "play vol/seek / keybd: 相对量，如 -10" },
            out = { type = "string", description = "shot/browser shot/book capture: 本地输出 png 路径（默认 ~/box-*.png）" },
            width = { type = "number",
                description = "shot/browser shot/book capture: 拉回本机后缩到这个宽度再交给 read（默认 "
                    .. "LITE_BOX_SHOT_WIDTH=1100；给 0 = 保留盒子原图 2560x1440，只在要看小字时用）。"
                    .. "read 看图按像素面积计 token，原图一张等于十几张缩图的成本。" },
            app = { type = "string", description = "shot: 仅 grabplane 缺失时的退路才用（desktop/reader）；正常走 DRM plane 截全屏" },
            timeout = { type = "number", description = "远端超时秒（exec 默认 20，book 默认 60，browser 默认 30-45）" },
            fix = { type = "boolean",
                description = "screen: 只在屏幕不在桌面手里时，试一次 view.restore 把显示器要回来（不杀进程、不重启桌面）" },
            tv = { type = "boolean", description = "要不要顺手开 Sony 电视并切到 HDMI2（默认 false：盒子画面接的是 BenQ 显示器，不碰电视）" },
            no_tv_check = { type = "boolean", description = "兼容旧调用：等价于 tv=false，可省略" },
            tv_port = { type = "number", description = "tv=true 时切哪个 HDMI 口，默认 2" },
        },
        required = { "action" },
    },
}

return {
    schema = SCHEMA,
    run = function(args, env)
        args = args or {}
        local action = args.action or "state"
        local fn = ACTIONS[action]
        if not fn then
            local names = {}
            for k in pairs(ACTIONS) do names[#names + 1] = k end
            table.sort(names)
            return "box: unknown action " .. tostring(action) .. "; 可用: " .. table.concat(names, "|")
        end
        local ok, B = pcall(lib, env)
        if not ok then return "error: box 载入 lib 失败: " .. tostring(B) end
        local block, note = tv_gate(args, env)
        if block then return block end
        local ok2, res = pcall(fn, B, args, env)
        if not ok2 then return "error: box " .. action .. ": " .. tostring(res) end
        return (note or "") .. res
    end,
}
