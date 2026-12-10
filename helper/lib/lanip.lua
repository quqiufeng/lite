-- helper/lib/lanip.lua — 本机所在网段 → 同网段设备的地址
--
-- 为什么需要它：家里盒子/电视都是 DHCP，路由重启一次 .125 就可能变 .137。
-- 但「本机 IP 的前三段」和它们恒等——本机和盒子在同一根线上同一个 /24。
-- 所以只记「最后的网段号」，地址每次现拼：
--
--   local lanip = require("helper.lib.lanip")  -- 或下面 loadfile 的用法
--   lanip.local_ip()     -- "192.168.1.10"（本机真实网卡地址）
--   lanip.prefix()       -- "192.168.1"（前三段）
--   lanip.host(125)      -- "192.168.1.125"（盒子）
--
-- 取 IP 本身复用 core/netif（FFI 调 getifaddrs，不 shell 出去问 `ip`/`hostname -I`，
-- 也不产生子进程）。本文件只补两件 netif 没有的事：**排除虚拟网卡**、**拼前三段**。
--
-- 为什么必须排虚拟网卡：lxcbr0/docker0 也是 10.x 或 172.17.x 的私网 /24，
-- 而且同样 up。netif 的排序在掩码长度并列时按网卡名字典序走——那意味着
-- 「br0 < enp34s0」时它会挑中网桥，拼出来的 172.17.0.125 谁也连不上。
-- 这不是假想：本机 lxcbr0(10.0.3.1) 与 enp34s0(192.168.1.10) 都是 /24，现在
-- 只是靠 "e" < "l" 侥幸选中真实网卡。判据换成「名字像不像虚拟设备」才稳。
--
-- 显式覆盖：LITE_LAN_IP 直接指定本机地址（比如机器有多根真网线、自动挑错时）。

local M = {}

-- 名字命中这些前缀/模式的，一律不参与「本机网段」判定。
local VIRTUAL = {
    "^lo$", "^lxc", "^docker", "^br%-", "^br%d", "^virbr", "^veth", "^vnet",
    "^tap", "^tun", "^zt", "^tailscale", "^wg%d", "^virbr", "^cni", "^flannel",
}

local function is_virtual(name)
    for _, pat in ipairs(VIRTUAL) do
        if name:find(pat) then return true end
    end
    return false
end

-- 本机真实网卡地址。nil = 一根网线都没插（此时调用方该退回写死的兜底地址）。
function M.local_ip()
    local override = os.getenv("LITE_LAN_IP")
    if override and override ~= "" then return override end

    local ok, netif = pcall(require, "core.netif")
    if not ok or type(netif) ~= "table" then
        -- 脱离 lite 进程单独跑时（比如 lua 脚本直调）没有 package.path，退回问内核。
        local p = io.popen("ip -4 route get 1.1.1.1 2>/dev/null")
        if p then
            local out = p:read("*a") or ""
            p:close()
            local ip = out:match("src%s+(%d+%.%d+%.%d+%.%d+)")
            if ip then return ip end
        end
        return nil
    end

    -- 第一优先：up、非回环、非虚拟、私网。顺序已经由 netif 稳定排好。
    for _, r in ipairs(netif.ipv4_list()) do
        if r.up and not r.loop and r.private and not is_virtual(r.name) then
            return r.ip
        end
    end
    -- 第二优先：真网卡上的任何地址（公网直连的小机器）。
    for _, r in ipairs(netif.ipv4_list()) do
        if r.up and not r.loop and not is_virtual(r.name) then
            return r.ip
        end
    end
    -- 最后才交给 netif 自己的判据（含虚拟网卡，聊胜于无）。
    return netif.lan_ip()
end

-- 本机所在 /24 的前三段："192.168.1"。取不到地址时给 nil。
function M.prefix()
    local ip = M.local_ip()
    if not ip then return nil end
    local pre = ip:match("^(%d+%.%d+%.%d+)%.%d+$")
    return pre
end

-- 同网段第 last 号机："192.168.1.125"。
-- 取不到本机 IP 时返回 nil —— 调用方必须自己决定兜底，不要在这里编一个网段。
function M.host(last)
    local pre = M.prefix()
    if not pre then return nil end
    return pre .. "." .. tostring(last)
end

-- 排错用：一次看清「本机是谁、拼出来什么」。box{action="net"} 就印这个。
function M.info(targets)
    local ip, pre = M.local_ip(), M.prefix()
    local lines = {
        "本机 IP：" .. (ip or "取不到（网线没插？）"),
        "前三段：" .. (pre or "—"),
    }
    for _, t in ipairs(targets or {}) do
        local addr = M.host(t.last)
        lines[#lines + 1] = string.format("%s：%s（末段 %d）", t.name,
            addr or ("取不到本机 IP，退回 " .. tostring(t.fallback)), t.last)
    end
    return table.concat(lines, "\n")
end

return M
