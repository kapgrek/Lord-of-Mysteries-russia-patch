-- AbsoluteRU FFI capability probe (TASK-055, docs/tasks/TASK-055-key-ffi-probe.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and KeyProbe = true. It is a *capability probe only*, a step
-- toward reading the container AES key from the game's own runtime (LuaJIT ffi), which
-- reads this process's OWN memory and is not an external debugger/scanner.
--
-- This module DOES NOT search for a key, DOES NOT dump memory and DOES NOT decrypt
-- anything. Once per session (armed on the first UIComponent.Open, like ModelProbe) it
-- writes a few "[AbsruKey]" lines to C7.log answering four yes/no questions, each in its
-- own pcall:
--   1. is LuaJIT ffi available (require "ffi");
--   2. can it read its own module image (GetModuleHandleA(nil) -> "MZ");
--   3. does the system AES work (bcrypt.dll, AES-256-ECB of a zero block under a zero
--      key, a throwaway 16-byte result -- confirms a native AES oracle, no Lua crypto);
--   4. how large is this process's own committed/readable address space (VirtualQuery).
-- The only bytes ever printed are the 2-byte MZ signature and the 16-byte test AES output
-- of all-zero inputs -- neither is a secret. The actual key reader is a later task
-- (TASK-056) and is only written if this probe comes back green.
--
-- Constraints (as TASK-050): the game is never launched or written to by this code, every
-- engine/ffi call is wrapped in pcall, and the module stays silent unless KeyProbe = true.

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local warn, get, nowMs, importSafe, stamp = U.warn, U.get, U.nowMs, U.importSafe, U.stamp

local M = {}
local S = { started = false, disabled = false, done = false, lines = {} }

-- Windows memory constants.
local MEM_COMMIT  = 0x1000
local MEM_PRIVATE = 0x20000
local MEM_IMAGE   = 0x1000000
local PAGE_GUARD    = 0x100
local READABLE_BITS = 0xEE  -- READONLY|READWRITE|WRITECOPY|EXECUTE_READ|EXECUTE_READWRITE|EXECUTE_WRITECOPY
local WRITABLE_BITS = 0xCC  -- READWRITE|WRITECOPY|EXECUTE_READWRITE|EXECUTE_WRITECOPY
local REGION_MAX = 300000   -- hard cap on VirtualQuery iterations
local REGION_MS  = 250      -- wall-clock budget for the region walk

-- Every line goes to an in-memory buffer (flushed to a text file via the engine file API,
-- which works at mod-load time when C7.log does not -- TASK-007) and, as a secondary
-- channel, to C7.log via warn() for when the logger happens to be up.
local function logline(message)
    local line = "[AbsruKey] " .. message
    S.lines[#S.lines + 1] = line
    warn(line)
end

-- Proven file sink: LuaFunctionLibrary.SaveStringContentToFile, exactly as AbsruModelProbe
-- (which writes files successfully at load time). Writes the whole buffer so far.
local function flushFile(name)
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        return false
    end
    local content = table.concat(S.lines, "\n") .. "\n"
    local ok, result = pcall(S.save, content, S.dir .. name)
    return ok and result ~= false
end

-- "cdata<void *>: 0x00007FF6..." -> "0x00007ff6..."
local function ptrHex(ptr)
    local s = tostring(ptr)
    return (s:match("0[xX]%x+")) or s
end

-- ASCII Lua string -> zero-terminated wchar_t[] (Windows UTF-16, 2 bytes).
local function wstr(ffi, text)
    local n = #text
    local buf = ffi.new("wchar_t[?]", n + 1)
    for i = 1, n do
        buf[i - 1] = text:byte(i)
    end
    buf[n] = 0
    return buf
end

local function hexBytes(ptr, count)
    local parts = {}
    for i = 0, count - 1 do
        parts[#parts + 1] = string.format("%02X", ptr[i])
    end
    return table.concat(parts, " ")
end

-- Step 2: read this process's own exe image base and its first two bytes (expect MZ).
local function stepSelfRead(ffi, k32, out)
    local base = k32.GetModuleHandleA(nil)
    if base == nil then
        logline("selfread=err GetModuleHandleA returned null")
        return
    end
    local bytes = ffi.cast("uint8_t*", base)
    local mz = hexBytes(bytes, 2)
    out.exeBase = base
    out.selfread = (mz == "4D 5A")
    logline("selfread=ok base=" .. ptrHex(base) .. " mz=" .. mz)
end

-- Step 3: native AES-256-ECB oracle via bcrypt. Zero key, zero block -> 16-byte output.
local function stepBcrypt(ffi, out)
    local okLoad, bcrypt = pcall(ffi.load, "bcrypt")
    if not okLoad or bcrypt == nil then
        logline("bcrypt=err load failed: " .. tostring(bcrypt))
        return
    end
    local alg = ffi.new("void*[1]")
    if bcrypt.BCryptOpenAlgorithmProvider(alg, wstr(ffi, "AES"), nil, 0) ~= 0 then
        logline("bcrypt=err OpenAlgorithmProvider")
        return
    end
    local ok = (function()
        local ecb = wstr(ffi, "ChainingModeECB")
        if bcrypt.BCryptSetProperty(alg[0], wstr(ffi, "ChainingMode"),
                ffi.cast("uint8_t*", ecb), (#"ChainingModeECB" + 1) * 2, 0) ~= 0 then
            logline("bcrypt=err SetProperty(ChainingMode)")
            return false
        end
        local olen = ffi.new("uint32_t[1]")
        local res = ffi.new("uint32_t[1]")
        if bcrypt.BCryptGetProperty(alg[0], wstr(ffi, "ObjectLength"),
                ffi.cast("uint8_t*", olen), 4, res, 0) ~= 0 then
            logline("bcrypt=err GetProperty(ObjectLength)")
            return false
        end
        local keyObj = ffi.new("uint8_t[?]", olen[0])
        local secret = ffi.new("uint8_t[32]")  -- 32 zero bytes
        local key = ffi.new("void*[1]")
        if bcrypt.BCryptGenerateSymmetricKey(alg[0], key, keyObj, olen[0], secret, 32, 0) ~= 0 then
            logline("bcrypt=err GenerateSymmetricKey")
            return false
        end
        local input = ffi.new("uint8_t[16]")   -- 16 zero bytes
        local output = ffi.new("uint8_t[16]")
        local ocb = ffi.new("uint32_t[1]")
        local st = bcrypt.BCryptEncrypt(key[0], input, 16, nil, nil, 0, output, 16, ocb, 0)
        bcrypt.BCryptDestroyKey(key[0])
        if st ~= 0 or ocb[0] ~= 16 then
            logline("bcrypt=err Encrypt st=" .. tostring(st) .. " out=" .. tostring(ocb[0]))
            return false
        end
        logline("bcrypt=ok out=" .. hexBytes(output, 16))
        return true
    end)()
    pcall(bcrypt.BCryptCloseAlgorithmProvider, alg[0], 0)
    out.bcrypt = ok
end

-- Step 4: walk this process's own address space; size up the committed/readable regions.
local function stepRegions(ffi, k32, out)
    local bit = require("bit")
    local band = bit.band
    local exeBaseU = out.exeBase ~= nil and ffi.cast("uintptr_t", out.exeBase) or nil
    local mbi = ffi.new("AbsruMBI")
    local size = ffi.sizeof(mbi)
    local addr = ffi.new("uintptr_t", 0)
    local commit, commitBytes, privRwBytes, imageBytes, exeBytes = 0, 0, 0, 0, 0
    local iters, capped, t0 = 0, false, nowMs()
    while true do
        iters = iters + 1
        if iters > REGION_MAX or (nowMs() - t0) > REGION_MS then
            capped = true
            break
        end
        if k32.VirtualQuery(ffi.cast("void*", addr), mbi, size) == 0 then
            break
        end
        local region = tonumber(mbi.RegionSize)
        if region == nil or region <= 0 then
            break
        end
        if mbi.State == MEM_COMMIT then
            local protect = mbi.Protect
            local readable = band(protect, PAGE_GUARD) == 0 and band(protect, READABLE_BITS) ~= 0
            if readable then
                commit = commit + 1
                commitBytes = commitBytes + region
                if mbi.Type == MEM_PRIVATE and band(protect, WRITABLE_BITS) ~= 0 then
                    privRwBytes = privRwBytes + region
                end
                if mbi.Type == MEM_IMAGE then
                    imageBytes = imageBytes + region
                    if exeBaseU ~= nil and ffi.cast("uintptr_t", mbi.AllocationBase) == exeBaseU then
                        exeBytes = exeBytes + region
                    end
                end
            end
        end
        local nextAddr = ffi.cast("uintptr_t", mbi.BaseAddress) + mbi.RegionSize
        if nextAddr <= addr then
            break
        end
        addr = nextAddr
    end
    local function mb(bytes) return string.format("%.1f", bytes / 1048576) end
    out.regions = commit > 0
    logline(string.format(
        "regions commit=%d commit_mb=%s privrw_mb=%s image_mb=%s exe_base=%s exe_size=0x%X%s",
        commit, mb(commitBytes), mb(privRwBytes), mb(imageBytes),
        out.exeBase ~= nil and ptrHex(out.exeBase) or "n/a", exeBytes,
        capped and (" capped iters=" .. iters) or ""))
end

-- One-shot probe: ffi? self-read? system AES? own regions? Each step guarded; on any
-- step error, "[AbsruKey] error ..." and the probe still reports a summary.
local function probe()
    if S.done or S.disabled then
        return
    end
    S.done = true
    local out = { ffi = false, selfread = false, bcrypt = false, regions = false }

    local okFfi, ffi = pcall(require, "ffi")
    if not okFfi or type(ffi) ~= "table" then
        logline("ffi=no err=" .. tostring(ffi))
        logline("probe done ffi=n selfread=n bcrypt=n regions=n")
        return
    end
    out.ffi = true
    logline("ffi=yes")

    -- One cdef for every Win32 function and the MEMORY_BASIC_INFORMATION layout
    -- (own struct name, so it cannot clash with the game's own ffi declarations).
    local okCdef, cdefErr = pcall(ffi.cdef, [[
        typedef struct {
            void*    BaseAddress;
            void*    AllocationBase;
            uint32_t AllocationProtect;
            size_t   RegionSize;
            uint32_t State;
            uint32_t Protect;
            uint32_t Type;
        } AbsruMBI;
        void*  GetModuleHandleA(const char* name);
        size_t VirtualQuery(const void* addr, AbsruMBI* buf, size_t len);
        int BCryptOpenAlgorithmProvider(void** ph, const wchar_t* algId, const wchar_t* impl, uint32_t flags);
        int BCryptSetProperty(void* h, const wchar_t* prop, uint8_t* input, uint32_t cbInput, uint32_t flags);
        int BCryptGetProperty(void* h, const wchar_t* prop, uint8_t* output, uint32_t cbOutput, uint32_t* res, uint32_t flags);
        int BCryptGenerateSymmetricKey(void* alg, void** phKey, uint8_t* keyObj, uint32_t cbKeyObj, uint8_t* secret, uint32_t cbSecret, uint32_t flags);
        int BCryptEncrypt(void* key, uint8_t* input, uint32_t cbInput, void* pad, uint8_t* iv, uint32_t cbIV, uint8_t* output, uint32_t cbOutput, uint32_t* res, uint32_t flags);
        int BCryptDestroyKey(void* key);
        int BCryptCloseAlgorithmProvider(void* alg, uint32_t flags);
    ]])
    if not okCdef then
        -- A redefinition from the game's own ffi use is fine; anything else we note.
        logline("cdef note: " .. tostring(cdefErr))
    end

    local okK32, k32 = pcall(ffi.load, "kernel32")
    if not okK32 or k32 == nil then
        k32 = ffi.C  -- kernel32 symbols are in the default namespace on Windows
    end

    local ok, err

    ok, err = pcall(stepSelfRead, ffi, k32, out)
    if not ok then logline("error selfread: " .. tostring(err)) end

    ok, err = pcall(stepBcrypt, ffi, out)
    if not ok then logline("error bcrypt: " .. tostring(err)) end

    ok, err = pcall(stepRegions, ffi, k32, out)
    if not ok then logline("error regions: " .. tostring(err)) end

    local function yn(v) return v and "y" or "n" end
    logline("probe done ffi=" .. yn(out.ffi) .. " selfread=" .. yn(out.selfread)
        .. " bcrypt=" .. yn(out.bcrypt) .. " regions=" .. yn(out.regions))
    flushFile("key_probe.txt")
end

function M.Start(loader, runtimeFixes, version, diag)
    if S.started then
        return not S.disabled
    end
    S.started = true
    local flag = type(loader) == "table" and type(loader.DevFlags) == "table" and loader.DevFlags.KeyProbe
    if not flag then
        S.disabled = true
        return false
    end
    S.version = tostring(version)

    -- Resolve the proven file sink (works at load time, unlike C7.log -- TASK-007). Same
    -- recipe as AbsruModelProbe: <Saved>/Mods/logs/key/ via SaveStringContentToFile.
    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/key/"
        end
    end
    logline("start version=" .. S.version .. " save=" .. tostring(S.save ~= nil)
        .. " dir=" .. tostring(S.dir) .. " at=" .. tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs()))
    flushFile("key_start.txt")

    -- The capability probe needs only ffi and this process's own memory -- no UI -- so run it
    -- now; the engine file API is already up at load time. OnPanelOpen is a late fallback.
    pcall(probe)
    return true
end

-- Fallback only: Start already runs the probe at load time. If that was somehow too early
-- for a step, retry once a panel is open (probe is guarded by S.done so it never runs twice).
function M.OnPanelOpen(component)
    if not S.started or S.disabled or S.done then
        return
    end
    pcall(probe)
end

M.State = S

return M
