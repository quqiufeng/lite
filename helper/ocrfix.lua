return {
  run = function(args, env)
    local out = {}
    package.loaded["ffi.ocr"] = nil
    out[#out+1] = "package.loaded['ffi.ocr'] cleared"

    local T = package.loaded["core.tools"]
    if not T then
      out[#out+1] = "core.tools NOT loaded (ocr_class_patched=no)"
    else
      if not T._ocrfix_patched and T.ocr then
        local old = T.ocr
        T.ocr = function(self, ...)
          -- 每次调用前把实例上钉住的旧模块句柄清掉，逼它重新 require
          self.ocr_module = nil
          return old(self, ...)
        end
        T._ocrfix_patched = true
      end
      out[#out+1] = "core.tools patched, ocr_module will be re-required"
    end
    return table.concat(out, "; ")
  end,
}