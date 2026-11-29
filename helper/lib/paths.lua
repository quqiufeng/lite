-- helper/lib/paths.lua — helper/ 与 lite 数据目录的定位
--
-- 为什么要有这一层：这些脚本原来把 `/root/...` 写死（盒子上 HOME=/root），
-- 换台机器（本机 HOME=/home/xxx，或源码树里直接跑）就全废。统一走这里：
--   源码树   /home/xxx/Desktop/lite/helper        ← 本文件自己的位置推出来
--   安装版   /root/.local/share/lite/helper       ← 同上（打包时整目录拷过去）
--   盒子     /root/helper                          ← 同上
-- 所以「本文件在哪」比任何环境变量都准；环境变量只用来覆盖特殊情况。
--
--   local P = dofile(here .. "/../lib/paths.lua")   -- CLI 脚本（helper/voice/*.lua）
--   P.helper("tts.lua")  P.models("whisper/ggml-base-q5_1.bin")  P.DATA/BIN/MODELS
local M = {}

local src = ((debug.getinfo(1, "S") or {}).source or ""):gsub("^@", "")
M.HOME   = os.getenv("HOME") or "/root"
local dir = src:match("^(.*)/lib/[^/]+$") or os.getenv("LITE_HELPER_DIR")
-- dofile("helper/lib/paths.lua") 这种相对装载拿到的是相对路径；按 PWD 补成绝对，
-- 否则换了 cwd 之后 helper_file() 就指向别处（PWD 由 shell 设，重定向 cwd 时也基本可信）。
if dir and dir ~= "" and dir:sub(1, 1) ~= "/" then
    dir = (os.getenv("PWD") or "") .. "/" .. dir
end
M.HELPER = dir or (M.HOME .. "/helper")
-- lite 的数据目录（bin/lib/models 都在这儿）；LITE_HOME 与 helper/build.sh 同一个名字
M.DATA   = (os.getenv("LITE_HOME") and os.getenv("LITE_HOME") ~= "" and os.getenv("LITE_HOME"))
        or (M.HOME .. "/.local/share/lite")
M.BIN    = M.DATA .. "/bin"
M.LIB    = M.DATA .. "/lib"
M.MODELS = os.getenv("LITE_MODELS") or (M.HOME .. "/models")

function M.helper(rel) return M.HELPER .. "/" .. tostring(rel or "") end
function M.model(rel)  return M.MODELS .. "/" .. tostring(rel or "") end
function M.bin(rel)    return M.BIN .. "/" .. tostring(rel or "") end
function M.lib(rel)    return M.LIB .. "/" .. tostring(rel or "") end

function M.exists(p)
    local f = io.open(p, "rb")
    if f then f:close() return true end
    return false
end

-- first({a, b, c}) → 第一个存在的路径；都不在返回 nil
function M.first(list)
    for _, p in ipairs(list) do
        if p and p ~= "" and M.exists(p) then return p end
    end
    return nil
end

return M
