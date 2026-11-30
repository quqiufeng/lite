-- PP-OCRv4 FFI（libocr_simple.so + ONNX Runtime）。
local ffi = require("ffi")
local cjson = require("cjson")
local Text = require("core.text")


ffi.cdef[[
typedef struct ocr_simple_t ocr_simple_t;
ocr_simple_t *ocr_simple_create(const char *det, const char *rec, const char *dict);
char *ocr_simple_run(ocr_simple_t *h, const char *image_path);
void ocr_simple_free(char *s);
void ocr_simple_destroy(ocr_simple_t *h);

int open(const char *pathname, int flags, unsigned int mode);
int close(int fd);
int dup(int oldfd);
int dup2(int oldfd, int newfd);
]]

local function env(name)
    local v = os.getenv(name)
    if v and v ~= "" then return v end
    return nil
end

-- 找模型/lib 别只看 cwd 和 LITE_ROOT：插件进程（helper/*.lua，会话里动态起的）
-- 里 LITE_ROOT 未必指向仓库，cwd 也可能是任意 workspace，于是 OCR 在插件里恒
-- "models not found" → 插件全走 blind 盲点分支。本文件固定住在
-- <root>/lua/ffi/ocr.lua（安装后 dist/lite-linux-<arch>/lua/ffi/ocr.lua 同理），
-- 从自身路径反推 <root> 最可靠。
-- 顺序：LITE_ROOT（显式覆盖）→ 自身路径推出来的根 → cwd。
local function self_root()
    local src = (debug.getinfo(1, "S") or {}).source or ""
    local path = src:match("^@(.+)$")
    local dir = path and path:match("^(.*)/[^/]+$")
    local root = dir and dir:match("^(.*)/[^/]+/[^/]+$")  -- lua/ffi/x.lua
    if root and root ~= "" then return root end
end

local ROOTS = {}
for _, r in ipairs({ env("LITE_ROOT"), self_root(), "." }) do
    r = (r or ""):gsub("/+$", "")
    if r ~= "" and r ~= "/" then ROOTS[#ROOTS + 1] = r end
end
local ROOT = ROOTS[1] or "."

-- 每个候选都按所有已知根展开，谁先命中用谁
local function under(subs)
    local out = {}
    for _, base in ipairs(ROOTS) do
        for _, sub in ipairs(subs) do out[#out + 1] = base .. sub end
    end
    return out
end

local function first_file(paths)
    for _, path in ipairs(paths) do
        if path then
            local f = io.open(path, "rb")
            if f then f:close(); return path end
        end
    end
    return nil
end

local LIB = env("LITE_OCR_LIB") or first_file(under({
    "/lib/libocr_simple.so",
    "/third_party/ocr/lib/libocr_simple.so",
}))

if not LIB then
    LIB = first_file({ "/usr/lib/libocr_simple.so", "/usr/local/lib/libocr_simple.so" })
end

local MODELS = env("LITE_OCR_MODELS")
if MODELS then
    -- 环境变量是目录，人写的时候几乎不会带尾斜杠（`/data/models/ocr`），
    -- 而下面拼的是 MODELS .. "ch_PP-OCRv4_det_infer.onnx" → 会拼成
    -- `/data/models/ocrch_PP-OCRv4_det_infer.onnx`，于是 ready() 报三个模型
    -- 全缺、插件里的 OCR 静默返回空（微信搜索退化成 blind 盲点）。统一归一化。
    MODELS = MODELS:gsub("/+$", "") .. "/"
else
    local _cand = under({
        "/models/ocr/ch_PP-OCRv4_det_infer.onnx",
        "/third_party/ocr/models/ocr/ch_PP-OCRv4_det_infer.onnx",
    })
    -- 模型 15MB 不进 git：本机摆 /data/models/ocr，盒子摆 ~/models/ocr。
    -- 只查 $LITE_ROOT/models 下面的话，安装版永远报 "models not found"，
    -- 而 ocrd.c 那边早有同样的自动目录 —— 两边候选必须对齐（123 上实测）。
    local _home = (os.getenv("HOME") or ""):gsub("/+$", "")
    local _lite = (os.getenv("LITE_HOME") or (_home ~= "" and (_home .. "/.local/share/lite") or "")):gsub("/+$", "")
    for _, d in ipairs({ _lite ~= "" and (_lite .. "/models/ocr") or "",
                         _home ~= "" and (_home .. "/models/ocr") or "",
                         "/data/models/ocr" }) do
        if d ~= "" then _cand[#_cand + 1] = d .. "/ch_PP-OCRv4_det_infer.onnx" end
    end
    MODELS = first_file(_cand)
    if MODELS then MODELS = MODELS:match("^(.*)/[^/]+$") .. "/" end
end

local ORT_CANDIDATES = { env("LITE_ORT") or "" }
for _, p in ipairs(under({
    "/lib/libonnxruntime.so.1",
    "/lib/libonnxruntime.so",
    -- 随包的 sherpa/ORT 走 $ORIGIN 放进 lib/sherpa：sysroot 里那份 arm64 ORT 的
    -- soname 是 libonnxruntime.so（**没有** .so.1 后缀），只列 .so.1 会让进程内 OCR
    -- 在盒子上报加载失败，而守护进程只用 rpath 找得到 —— 两边不一致最难查。
    "/lib/sherpa/libonnxruntime.so.1",
    "/lib/sherpa/libonnxruntime.so",
    "/third_party/ocr/lib/libonnxruntime.so.1",
})) do
    ORT_CANDIDATES[#ORT_CANDIDATES + 1] = p
end
ORT_CANDIDATES[#ORT_CANDIDATES + 1] = "/usr/local/lib/libonnxruntime.so.1"
ORT_CANDIDATES[#ORT_CANDIDATES + 1] = "/usr/lib/libonnxruntime.so.1"

local M = {}
local lib, handle, load_err, tried

-- 退出时的 SIGSEGV（123 实测 rc=139）：LuaJIT 在 lua_close 里会把 ffi.load 拿到的
-- 句柄 dlclose 掉（third_party/luajit/src/lj_clib.c:137），而 OCR 的句柄链是
-- libocr_simple.so → libonnxruntime.so，ORT 又起了一池工作线程
-- （ThreadPoolTempl::WorkerLoop）。映射被 munmap 后线程还在跑 → 崩在 WorkerLoop。
-- 后果比崩溃本身严重：主进程走过进程内 OCR 再正常退出，退出码不是 75，/reboot 就失效。
-- 修法：加载前先自己 dlopen 一份带 RTLD_NODELETE 的引用，LuaJIT 那边 dlclose 也不卸载。
local RTLD_NOW, RTLD_NODELETE = 0x2, 0x1000
local dlopen
do
    local ok = pcall(function()
        ffi.cdef("void *dlopen(const char *file, int flags);")
        dlopen = ffi.C.dlopen
    end)
    if not ok then dlopen = nil end -- 拿不到就退回老行为（崩也只是退出码问题）
end
local pinned = {}
local function pin(path)
    if not dlopen or not path or path == "" or pinned[path] then return end
    pinned[path] = true
    pcall(dlopen, path, RTLD_NOW + RTLD_NODELETE)
end

local function load_ort()
    for _, path in ipairs(ORT_CANDIDATES) do
        if path and path ~= "" then
            local f = io.open(path, "rb")
            if f then
                f:close()
                pin(path)
                local ok = pcall(ffi.load, path, true)
                if ok then return true end
            end
        end
    end
    return false
end

-- 已知噪声：libocr_simple 无条件尝试 CUDA EP，随包只有 CPU 版 onnxruntime，
-- 这段失败信息是预期内的（见 ready() 里的说明）。只过滤这几类，其余照常输出。
local NOISE = {
    "Failed to load library",
    "Failed to load shared library",
    "CUDA not available",
    "AppendExecutionProvider_Cuda",
    "libonnxruntime_providers_cuda.so",
    "provider_bridge_ort.cc",
    "ONNXRuntimeError",
    "VerifyEachNodeIsAssignedToAnEp",
    "Rerunning with verbose output",
    "tensorrt_execution_provider",
}

local function is_noise(line)
    for _, pat in ipairs(NOISE) do
        if line:find(pat, 1, true) then return true end
    end
    -- ORT 的彩色输出会单独留一行 "^[[1;31m" / "^[[m"
    if line:match("^%[?%[?[%d;]*m$") or line:match("^%[m$") then return true end
    return false
end

-- 临时把 fd 1/2 都指到临时文件，跑 fn，再还原并把非噪声行回放到 stderr。
-- 必须两个都接管：libocr_simple 的诊断走 **stdout**，ORT 自己的日志走 stderr。
local last_capture = ""

local function with_output_filtered(fn)
    local tmp = os.tmpname()
    local fd = ffi.C.open(tmp, 0x242, 420)      -- O_RDWR|O_CREAT|O_TRUNC, 0644
    if fd < 0 then return fn() end
    local saved_out, saved_err = ffi.C.dup(1), ffi.C.dup(2)
    if saved_out < 0 or saved_err < 0 then
        if saved_out >= 0 then ffi.C.close(saved_out) end
        if saved_err >= 0 then ffi.C.close(saved_err) end
        ffi.C.close(fd)
        return fn()
    end
    io.flush()
    ffi.C.dup2(fd, 1)
    ffi.C.dup2(fd, 2)
    local results = { pcall(fn) }
    ffi.C.dup2(saved_out, 1)
    ffi.C.dup2(saved_err, 2)
    ffi.C.close(saved_out)
    ffi.C.close(saved_err)
    ffi.C.close(fd)

    local f = io.open(tmp, "rb")
    local cap = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(tmp)
    last_capture = cap
    for line in (cap .. "\n"):gmatch("(.-)\n") do
        local text = line:gsub("\27%[[%d;]*m", "")
        if text:match("%S") and not is_noise(text) then
            io.stderr:write(text, "\n")
        end
    end
    local unpack = unpack or table.unpack
    return unpack(results)
end

-- 只验证「动态库能不能加载」：ORT 已链接、libocr_simple 的版本符号能解析。
-- 不碰模型文件 —— 否则 dist 不带模型时，ort_link.sh 会把链接误判为失败。
-- 返回 true / false, err。
function M.loadable()
    if lib then return true end
    if not LIB then return false, "libocr_simple.so not found (set LITE_OCR_LIB)" end
    load_ort()
    pin(LIB)
    local ok, h = pcall(ffi.load, LIB)
    if not ok then
        return false, "OCR library not available: " .. tostring(h)
    end
    lib = h
    return true
end

function M.ready()
    if handle then return true end
    if tried then return false, load_err end
    tried = true

    if not LIB then
        load_err = "libocr_simple.so not found (set LITE_OCR_LIB)"
        return false, load_err
    end
    if not MODELS then
        load_err = "PP-OCRv4 models not found "
            .. "(ocr is optional; set LITE_OCR_MODELS to the models dir)"
        return false, load_err
    end
    -- 三个文件缺一不可。逐个检查，别等到 create 返回 NULL 才给个看不懂的
    -- "cdata<struct ocr_simple_t *>: NULL"。
    local missing = {}
    for _, name in ipairs({ "ch_PP-OCRv4_det_infer.onnx",
                            "ch_PP-OCRv4_rec_infer.onnx",
                            "ppocr_keys_v1.txt" }) do
        local f = io.open(MODELS .. name, "rb")
        if f then f:close() else missing[#missing + 1] = name end
    end
    if #missing > 0 then
        load_err = string.format(
            "PP-OCRv4 models incomplete in %s (missing: %s). "
            .. "ocr is optional — copy the models there or set LITE_OCR_MODELS.",
            MODELS, table.concat(missing, ", "))
        return false, load_err
    end

    load_ort()
    pin(LIB)
    local ok, h = pcall(ffi.load, LIB)
    if not ok then
        load_err = "OCR library not available: " .. tostring(h)
        return false, load_err
    end
    lib = h

    -- libocr_simple.so 无条件尝试 CUDA EP。随包只带 CPU 版 onnxruntime，
    -- 于是每次初始化都往 stderr 打一段红色的
    --   [E:onnxruntime:...] FAIL : Failed to load library .../libonnxruntime_providers_cuda.so
    -- 然后回退 CPU。这条是**预期行为**（我们故意不打包 329MB 的 CUDA provider），
    -- 实测 CUDA 对单张小图反而慢 3 倍（2.4s vs 0.8s），CPU 才是正确默认。
    -- 所以初始化期间临时接管 fd 2，过滤掉这段噪声，其余照常回放。
    local okc, res = with_output_filtered(function()
        return lib.ocr_simple_create(
            MODELS .. "ch_PP-OCRv4_det_infer.onnx",
            MODELS .. "ch_PP-OCRv4_rec_infer.onnx",
            MODELS .. "ppocr_keys_v1.txt")
    end)
    if not okc or res == nil then
        load_err = "OCR init failed (models/onnxruntime): " .. tostring(res)
        return false, load_err
    end
    -- 后端状态按实测日志决定（libocr_simple 会打 "CUDA enabled" 或
    -- "CUDA not available, using CPU"）。不写死，否则 tools/cuda_provider.sh
    -- 链接 CUDA 之后这行就是错的。
    if last_capture:find("CUDA enabled", 1, true) then
        io.stderr:write("[OCR] backend: CUDA\n")
    else
        io.stderr:write("[OCR] backend: CPU "
            .. "(CUDA provider not linked; single images are faster on CPU)\n")
    end
    handle = res
    return true
end
-- 常驻 daemon（ocrd.service，unix socket /run/ocrd.sock）。
-- 进程内 handle 只对「同一个长命进程里反复 OCR」有效；而 lite -e 一次性调用、
-- 看门狗脚本、box 远端脚本每次都新起进程，白付 ~1.3s 模型加载。
-- daemon 把模型钉在内存里，单次请求 3.55s（一次性 4.87s）。连不上就静默回退。
local SOCK = env("LITE_OCR_SOCK") or "/run/ocrd.sock"

-- lite 主进程里 connect 可能已被别处 cdef 成 sockaddr_in（插件/HTTP 库），
-- 直接再声明 struct sockaddr_un 会撞签名。所以：
--   1) pcall 补声明，已存在就算了（同名函数重声明不同签名会抛，吞掉即可）；
--   2) 调用点统一 cast 成我们要的签名，绕开类型检查。
-- 结构体用私有名 lite_sun，避免和任何已有 sockaddr_un 冲突。
pcall(ffi.cdef, [[
struct lite_sun { unsigned short sun_family; char sun_path[108]; };
]])
pcall(ffi.cdef, [[
int socket(int domain, int type, int protocol);
long send(int fd, const void *buf, unsigned long len, int flags);
long recv(int fd, void *buf, unsigned long len, int flags);
int connect(int fd, const void *addr, unsigned int addrlen);
]])

local AF_UNIX, SOCK_STREAM = 1, 1
local c_socket, c_connect, c_send, c_recv
do
    local ok = pcall(function()
        c_socket  = ffi.cast("int (*)(int,int,int)", ffi.C.socket)
        c_connect = ffi.cast("int (*)(int,const void*,unsigned int)", ffi.C.connect)
        c_send    = ffi.cast("long (*)(int,const void*,unsigned long,int)", ffi.C.send)
        c_recv    = ffi.cast("long (*)(int,void*,unsigned long,int)", ffi.C.recv)
    end)
    if not ok then c_socket, c_connect, c_send, c_recv = nil end
end

local function daemon_call(path)
    if env("LITE_OCR_DAEMON") == "0" then return nil end
    if not c_socket then return nil end
    local fd = c_socket(AF_UNIX, SOCK_STREAM, 0)
    if fd < 0 then return nil end
    local addr = ffi.new("struct lite_sun")
    addr.sun_family = AF_UNIX
    ffi.copy(addr.sun_path, SOCK)
    if c_connect(fd, addr, ffi.sizeof(addr)) ~= 0 then
        ffi.C.close(fd)
        return nil                                    -- 没起 daemon：正常回退
    end
    local req = path .. "\n"
    if c_send(fd, req, #req, 0) < 0 then ffi.C.close(fd); return nil end
    local buf = ffi.new("char[?]", 65536)
    local chunks, total = {}, 0
    while total < 4194304 do                         -- 4MB 上限，防跑飞
        local n = c_recv(fd, buf, 65536, 0)
        if n <= 0 then break end
        local s = ffi.string(buf, n)
        chunks[#chunks + 1] = s
        total = total + n
        if s:sub(-1) == "\n" then break end
    end
    ffi.C.close(fd)
    local out = table.concat(chunks)
    if out == "" then return nil end
    out = out:gsub("\n$", "")
    if out:sub(1, 1) == "\1" then return nil end      -- daemon 报错
    return out
end

function M.raw(path)
    local via_sock = daemon_call(path)
    if via_sock then return via_sock end
    local ready, err = M.ready()
    if not ready then return nil, err end
    local ptr = lib.ocr_simple_run(handle, path)
    if ptr == nil then return nil, "OCR run failed" end
    local s = ffi.string(ptr)
    lib.ocr_simple_free(ptr)
    return s
end

-- libocr 把识别文本原样拼进 JSON，文本里的裸引号（如 `*"`）会让整串非法。
-- cjson 失败时按对象逐个捞回：每块的前缀固定是 `{"x":N,"y":N,"w":N,"h":N,"text":"`，
-- 块尾是 `"}`，块间以 `,{"x":` 分隔。
local function salvage(s)
    local out = {}
    local body = s:match("^%s*%[(.*)%]%s*$") or s
    local pos = 1
    while true do
        local _, after, x, y, w, h = body:find('"x":(%d+),"y":(%d+),"w":(%d+),"h":(%d+),"text":"', pos)
        if not x then break end
        local nxt = body:find(',{"x":', after + 1, true)
        local seg = body:sub(after + 1, (nxt or #body + 1) - 1)
        local text = seg:match('^(.-)"%s*%}%s*$')
        if text then
            out[#out + 1] = {
                x = tonumber(x), y = tonumber(y),
                w = tonumber(w), h = tonumber(h), text = text,
            }
        end
        if not nxt then break end
        pos = nxt
    end
    return out
end

local function decode(s)
    if not s or s == "" then return {} end
    s = Text.sanitize(s)
    local ok, res = pcall(cjson.decode, s)
    if ok and type(res) == "table" then return res end
    local clean = s:gsub("[%z\1-\8\11\12\14-\31]", " ")
    ok, res = pcall(cjson.decode, clean)
    if ok and type(res) == "table" then return res end
    return salvage(clean)
end

M.parse = decode

function M.run(path)
    local raw, err = M.raw(path)
    if not raw then return {}, err end
    return decode(raw)
end

function M.text(path)
    local boxes, err = M.run(path)
    if err then return "", {}, err end
    table.sort(boxes, function(a, b)
        local ay, by = tonumber(a.y) or 0, tonumber(b.y) or 0
        if math.abs(ay - by) > 6 then return ay < by end
        return (tonumber(a.x) or 0) < (tonumber(b.x) or 0)
    end)
    local parts = {}
    for _, b in ipairs(boxes) do
        local t = tostring(b.text or "")
        if t ~= "" then parts[#parts + 1] = t end
    end
    return table.concat(parts, " "), boxes
end

return M
