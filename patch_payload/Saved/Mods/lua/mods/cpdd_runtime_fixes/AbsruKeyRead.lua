-- AbsoluteRU container AES-key reader (TASK-056, docs/tasks/TASK-056-key-reader.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and KeyRead = true. It is the follow-up to the TASK-055
-- capability probe (AbsruKeyProbe), which came back green: LuaJIT ffi is available,
-- this process can read its OWN memory, and a native AES-256-ECB oracle via bcrypt.dll
-- works. This module uses exactly that -- it is NOT an external debugger/scanner and
-- never touches another process.
--
-- What it does: once a frame timer exists, it walks THIS process's own committed,
-- readable memory (VirtualQuery) and, at every 16-byte-aligned offset (KeyReadStride),
-- treats the 32 bytes there as a candidate AES-256 key and runs the oracle:
--     AES-256-ECB(candidate, 16 zero bytes) == C8 64 4C 29 33 0A 06 6C DE 3F EC E9 D9 47 0E 84
-- (the container key's fingerprint, docs/TEXTURE_GUIDE.md). A match is the key
-- (false-positive ~2^-128). The scan is frame-budgeted and resumable: it runs a few
-- milliseconds per tick, saves a cursor, and continues on the next tick. Region order:
-- MEM_PRIVATE RW first (the heap, where the decrypted key almost certainly lives), then
-- MEM_IMAGE writable, then MEM_MAPPED readable last.
--
-- SAFE READS (fix after the first in-game run crashed, 2026-11-28): the region list is
-- snapshotted once at setup but the scan runs for minutes, so by read time a region may
-- have been freed or reprotected (this crashed on a system-DLL image page at 0x7ffb...).
-- Dereferencing a candidate pointer directly then raises a hardware access violation, and
-- LuaJIT pcall does NOT catch SEH exceptions, so one bad read kills the whole process. So
-- we never dereference live memory: each region is copied in page-sized chunks into a
-- stable buffer via ReadProcessMemory(GetCurrentProcess(), ...), which RETURNS FALSE on an
-- inaccessible page instead of faulting; the oracle only ever reads the copied buffer, and
-- unreadable pages are skipped. GetCurrentProcess is the pseudo-handle (-1): this is still
-- entirely in-process (own memory, like TASK-055), no external access, ACE untouched.
--
-- Output goes to <Saved>/Mods/logs/key/ via LuaFunctionLibrary.SaveStringContentToFile
-- (proven to work at load time, when C7.log is not up yet -- TASK-055/TASK-007):
--   key_scan_progress.txt -- resumable cursor + counters, rewritten as the scan runs;
--   key_found.txt         -- on a match: the 32-byte key in hex, address, region kind/protect;
--   key_scan_done.txt     -- the whole address space scanned with no match;
--   key_scan_error.txt    -- any pcall failure (the game keeps running).
--
-- Constraints (as TASK-050/055): the game is never launched or written to by this code,
-- every ffi/engine call is wrapped in pcall, there is a hard per-frame budget so the game
-- never freezes, and the module stays silent (no memory touched) unless KeyRead = true.

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local warn, get, nowMs, importSafe, stamp = U.warn, U.get, U.nowMs, U.importSafe, U.stamp

local M = {}
local S = {
    started = false, disabled = false, armed = false, setupDone = false, done = false,
    stride = 16, budgetMs = 10, candTotal = 0, bytesTotal = 0, lastProgMs = 0,
}

-- Windows memory constants (same as AbsruKeyProbe stepRegions).
local MEM_COMMIT  = 0x1000
local MEM_PRIVATE = 0x20000
local MEM_MAPPED  = 0x40000
local MEM_IMAGE   = 0x1000000
local PAGE_GUARD    = 0x100
local READABLE_BITS = 0xEE  -- READONLY|READWRITE|WRITECOPY|EXECUTE_READ|EXECUTE_READWRITE|EXECUTE_WRITECOPY
local WRITABLE_BITS = 0xCC  -- READWRITE|WRITECOPY|EXECUTE_READWRITE|EXECUTE_WRITECOPY

local REGION_MAX = 300000   -- hard cap on VirtualQuery iterations
local REGION_MS  = 500      -- wall-clock budget for the region walk (one-off, at setup)
local CHECK_EVERY = 1024    -- candidates between wall-clock checks inside a quantum
local QUANTUM_MAX = 4000000 -- hard per-tick candidate cap (belt-and-braces vs. a bad clock)
local PROGRESS_MS = 1500    -- min wall time between key_scan_progress.txt rewrites
local FIRST_DELAY = 1       -- timer delay (s) before the first setup tick
local PAGE   = 4096         -- read granularity; a failed page is skipped, not the whole region
local BUFCAP = 16 * PAGE    -- stable copy buffer (a multiple of PAGE)

-- Container key fingerprint: AES-256-ECB(key, 16 zero bytes) == these 16 bytes.
-- Held in S.fp (a 16-entry byte table) so the scan is data-driven; the smoke test
-- overrides S.fp with a known test key's fingerprint before arming.
S.fp = { 0xC8, 0x64, 0x4C, 0x29, 0x33, 0x0A, 0x06, 0x6C,
         0xDE, 0x3F, 0xEC, 0xE9, 0xD9, 0x47, 0x0E, 0x84 }

-- Files ------------------------------------------------------------------------

local function writeFile(name, content)
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        return false
    end
    local ok, result = pcall(S.save, content, S.dir .. name)
    return ok and result ~= false
end

local function readFile(name)
    if type(S.load) ~= "function" or type(S.dir) ~= "string" then
        return nil
    end
    local ok, result = pcall(S.load, S.dir .. name)
    if ok and type(result) == "string" and result ~= "" then
        return result
    end
    return nil
end

local function writeError(where, err)
    S.disabled = true
    S.done = true
    writeFile("key_scan_error.txt",
        "[AbsruKeyRead] error at " .. tostring(where) .. ": " .. tostring(err) .. "\n"
        .. "stride=" .. tostring(S.stride) .. " cand=" .. tostring(S.candTotal) .. "\n")
end

-- "cdata<void *>: 0x00007FF6..." -> "0x00007ff6..."
local function ptrHex(ptr)
    local s = tostring(ptr)
    return (s:match("0[xX]%x+")) or s
end

local function hexBytes(ptr, count)
    local parts = {}
    for i = 0, count - 1 do
        parts[#parts + 1] = string.format("%02X", ptr[i])
    end
    return table.concat(parts, " ")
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

-- bcrypt -----------------------------------------------------------------------

-- Opens the AES-256-ECB provider ONCE for the whole scan and caches the algorithm
-- handle, the reusable key-object buffer and the 16-byte input/output buffers in C.
-- Per candidate only GenerateSymmetricKey -> Encrypt -> DestroyKey runs (minimal cycle;
-- CNG has no re-key on a live handle). Returns true on success.
local function setupCrypto(ffi)
    local C = {}
    local okLoad, bcrypt = pcall(ffi.load, "bcrypt")
    if not okLoad or bcrypt == nil then
        return nil, "bcrypt load: " .. tostring(bcrypt)
    end
    C.bcrypt = bcrypt
    local alg = ffi.new("void*[1]")
    if bcrypt.BCryptOpenAlgorithmProvider(alg, wstr(ffi, "AES"), nil, 0) ~= 0 then
        return nil, "OpenAlgorithmProvider"
    end
    C.alg = alg
    local ecb = wstr(ffi, "ChainingModeECB")
    if bcrypt.BCryptSetProperty(alg[0], wstr(ffi, "ChainingMode"),
            ffi.cast("uint8_t*", ecb), (#"ChainingModeECB" + 1) * 2, 0) ~= 0 then
        return nil, "SetProperty(ChainingMode)"
    end
    local olen = ffi.new("uint32_t[1]")
    local res = ffi.new("uint32_t[1]")
    if bcrypt.BCryptGetProperty(alg[0], wstr(ffi, "ObjectLength"),
            ffi.cast("uint8_t*", olen), 4, res, 0) ~= 0 then
        return nil, "GetProperty(ObjectLength)"
    end
    C.olen = olen[0]
    C.keyObj = ffi.new("uint8_t[?]", olen[0])
    C.key = ffi.new("void*[1]")
    C.input = ffi.new("uint8_t[16]")   -- 16 zero bytes, never changed
    C.output = ffi.new("uint8_t[16]")
    C.ocb = ffi.new("uint32_t[1]")
    return C
end

-- Build local upvalues for the hot path once setup succeeded.
local function bindHotPath(C)
    local bcrypt = C.bcrypt
    local gen, enc, destroy = bcrypt.BCryptGenerateSymmetricKey, bcrypt.BCryptEncrypt, bcrypt.BCryptDestroyKey
    local alg0 = C.alg[0]
    local keyObj, olen, key = C.keyObj, C.olen, C.key
    local input, output, ocb = C.input, C.output, C.ocb
    local fp = S.fp
    local f1, f2, f3, f4, f5, f6, f7, f8 = fp[1], fp[2], fp[3], fp[4], fp[5], fp[6], fp[7], fp[8]
    local f9, f10, f11, f12, f13, f14, f15, f16 = fp[9], fp[10], fp[11], fp[12], fp[13], fp[14], fp[15], fp[16]
    -- secret points straight at the candidate's 32 bytes in live memory; CNG copies them.
    return function(secret)
        if gen(alg0, key, keyObj, olen, secret, 32, 0) ~= 0 then
            return false
        end
        local st = enc(key[0], input, 16, nil, nil, 0, output, 16, ocb, 0)
        destroy(key[0])
        if st ~= 0 then
            return false
        end
        return output[0] == f1 and output[1] == f2 and output[2] == f3 and output[3] == f4
            and output[4] == f5 and output[5] == f6 and output[6] == f7 and output[7] == f8
            and output[8] == f9 and output[9] == f10 and output[10] == f11 and output[11] == f12
            and output[12] == f13 and output[13] == f14 and output[14] == f15 and output[15] == f16
    end
end

-- Regions ----------------------------------------------------------------------

-- Walk this process's own address space; return an ordered region list:
-- MEM_IMAGE writable, then MEM_PRIVATE RW, then MEM_MAPPED readable. Each entry is
-- { base = uintptr_t cdata, size = number, kind = "image"/"private"/"mapped", protect = number }.
local function enumRegions(ffi, k32)
    local bit = require("bit")
    local band = bit.band
    local mbi = ffi.new("AbsruKRMBI")
    local size = ffi.sizeof(mbi)
    local addr = ffi.new("uintptr_t", 0)
    local image, private, mapped = {}, {}, {}
    local iters, t0 = 0, nowMs()
    while true do
        iters = iters + 1
        if iters > REGION_MAX or (nowMs() - t0) > REGION_MS then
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
            if readable and region >= 32 then
                local writable = band(protect, WRITABLE_BITS) ~= 0
                local entry = { base = ffi.cast("uintptr_t", mbi.BaseAddress), size = region, protect = protect }
                if mbi.Type == MEM_IMAGE and writable then
                    entry.kind = "image"
                    image[#image + 1] = entry
                elseif mbi.Type == MEM_PRIVATE and writable then
                    entry.kind = "private"
                    private[#private + 1] = entry
                elseif mbi.Type == MEM_MAPPED then
                    entry.kind = "mapped"
                    mapped[#mapped + 1] = entry
                end
            end
        end
        local nextAddr = ffi.cast("uintptr_t", mbi.BaseAddress) + mbi.RegionSize
        if nextAddr <= addr then
            break
        end
        addr = nextAddr
    end
    -- MEM_PRIVATE RW first (the decrypted key almost certainly lives on the heap), then
    -- MEM_IMAGE writable, then MEM_MAPPED last. Every page is read through RPM, so a region
    -- that is freed/reprotected by read time is skipped, not faulted on.
    local ordered = {}
    for _, list in ipairs({ private, image, mapped }) do
        for _, entry in ipairs(list) do
            ordered[#ordered + 1] = entry
        end
    end
    return ordered, #image, #private, #mapped
end

-- Progress ---------------------------------------------------------------------

local function regionBaseHex(entry)
    if entry == nil then
        return "n/a"
    end
    return ptrHex(S.ffi.cast("void*", entry.base))
end

local function mbStr(bytes)
    return string.format("%.1f", bytes / 1048576)
end

local function writeProgress(status)
    local ri, off = S.ri, S.off
    local entry = S.regions and S.regions[ri] or nil
    local content = table.concat({
        "[AbsruKeyRead] progress",
        "version=" .. tostring(S.version),
        "stride=" .. tostring(S.stride) .. " budget_ms=" .. tostring(S.budgetMs),
        "regions image=" .. tostring(S.nImage) .. " private=" .. tostring(S.nPrivate)
            .. " mapped=" .. tostring(S.nMapped) .. " total=" .. tostring(S.regions and #S.regions or 0),
        "cursor ri=" .. tostring(ri) .. " off=" .. tostring(off)
            .. " kind=" .. tostring(entry and entry.kind or "n/a")
            .. " base=" .. regionBaseHex(entry),
        "candidates=" .. tostring(S.candTotal) .. " scanned_mb=" .. mbStr(S.bytesTotal),
        "status=" .. tostring(status),
        "updated=" .. tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs()),
        "",
    }, "\n")
    writeFile("key_scan_progress.txt", content)
    S.lastProgMs = nowMs()
end

-- Best-effort resume. Within one game session the in-memory cursor already resumes
-- across frame ticks; this only helps a scan split across game restarts. ASLR usually
-- moves the region bases, so a saved base rarely matches and the scan restarts -- safe.
local function tryResume()
    local text = readFile("key_scan_progress.txt")
    if text == nil then
        return
    end
    if text:find("status=found", 1, true) then
        S.done = true  -- already found in an earlier run; do not rescan
        return
    end
    local savedStride = tonumber(text:match("stride=(%d+)"))
    if savedStride ~= S.stride then
        return  -- different stride -> fresh scan
    end
    local base = text:match("base=(0[xX]%x+)")
    local off = tonumber(text:match("off=(%d+)"))
    if base == nil or off == nil then
        return
    end
    for index, entry in ipairs(S.regions) do
        if ptrHex(S.ffi.cast("void*", entry.base)) == base:lower() and off < entry.size then
            S.ri, S.off = index, off - (off % S.stride)
            S.candTotal = tonumber(text:match("candidates=(%d+)")) or 0
            S.bytesTotal = tonumber(text:match("scanned_mb=([%d%.]+)")) or 0
            S.bytesTotal = S.bytesTotal * 1048576
            S.resumed = true
            return
        end
    end
end

-- Found ------------------------------------------------------------------------

local function writeFound(entry, off, keyPtr)
    local addr = S.ffi.cast("void*", entry.base + off)
    local content = table.concat({
        "[AbsruKeyRead] FOUND container AES-256 key",
        "key=" .. hexBytes(keyPtr, 32),
        "address=" .. ptrHex(addr),
        "region_kind=" .. tostring(entry.kind),
        "region_base=" .. ptrHex(S.ffi.cast("void*", entry.base)),
        "region_protect=" .. string.format("0x%X", entry.protect),
        "stride=" .. tostring(S.stride),
        "candidates_checked=" .. tostring(S.candTotal),
        "scanned_mb=" .. mbStr(S.bytesTotal),
        "found_at=" .. tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs()),
        "",
    }, "\n")
    writeFile("key_found.txt", content)
end

local function writeDone()
    writeFile("key_scan_done.txt", table.concat({
        "[AbsruKeyRead] scan complete, no match",
        "stride=" .. tostring(S.stride),
        "regions image=" .. tostring(S.nImage) .. " private=" .. tostring(S.nPrivate)
            .. " mapped=" .. tostring(S.nMapped),
        "candidates_checked=" .. tostring(S.candTotal),
        "scanned_mb=" .. mbStr(S.bytesTotal),
        "done_at=" .. tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs()),
        "note=no 32 contiguous bytes matched; the key may be an expanded schedule or split -- see TASK-056",
        "",
    }, "\n"))
end

-- Scan -------------------------------------------------------------------------

-- Scans within the frame budget starting from the cursor (S.ri, S.off). Returns
-- "found", "done" or "yield". On "found"/"done" the final file is already written.
-- Copies consecutive readable pages of region `base` starting at the page-aligned region
-- offset `startOff` into S.buf, never dereferencing live memory directly. Returns
-- (runBytes, reason): runBytes is always a multiple of PAGE; reason is "cap" (buffer full),
-- "end" (region end reached) or "gap" (a page could not be read -- it is NOT included).
-- RPM returning FALSE on an unmapped/reprotected page is exactly what keeps the process
-- alive where a raw read would raise an access violation that pcall cannot catch.
local function fillRun(base, startOff, rsize)
    local cast = S.ffi.cast
    local rpm, proc, buf, readN = S.rpm, S.proc, S.buf, S.readN
    local filled = 0
    local pos = startOff
    while filled < BUFCAP and pos < rsize do
        local want = rsize - pos
        if want > PAGE then want = PAGE end
        if want > BUFCAP - filled then want = BUFCAP - filled end
        local ok = rpm(proc, cast("const void*", base + pos), cast("void*", buf + filled), want, readN)
        if ok ~= 0 and tonumber(readN[0]) == want then
            filled = filled + want
            pos = pos + want
        else
            return filled, "gap"  -- this page is skipped by the caller
        end
    end
    if filled >= BUFCAP then
        return filled, "cap"
    end
    return filled, "end"
end

local function scanQuantum()
    local test = S.test
    local buf = S.buf
    local regions = S.regions
    local stride = S.stride
    local deadline = nowMs() + S.budgetMs
    local ri, off = S.ri, S.off
    local sinceCheck, tickTotal = 0, 0
    local function flushCounters()
        S.candTotal = S.candTotal + sinceCheck
        S.bytesTotal = S.bytesTotal + sinceCheck * stride
        tickTotal = tickTotal + sinceCheck
        sinceCheck = 0
    end
    while ri <= #regions do
        local entry = regions[ri]
        local base, rsize = entry.base, entry.size
        if off + 32 > rsize then
            ri = ri + 1
            off = 0
        else
            local pageBase = off - (off % PAGE)
            local runBytes, reason = fillRun(base, pageBase, rsize)
            if runBytes == 0 then
                -- the page holding `off` is unreadable: skip exactly that page and retry
                off = pageBase + PAGE
            else
                local runEnd = pageBase + runBytes       -- region offset just past the copy
                while off + 32 <= runEnd do
                    local idx = off - pageBase
                    if test(buf + idx) then
                        S.ri, S.off = ri, off
                        S.candTotal = S.candTotal + sinceCheck + 1
                        S.bytesTotal = S.bytesTotal + (sinceCheck + 1) * stride
                        writeFound(entry, off, buf + idx)
                        writeProgress("found")
                        return "found"
                    end
                    off = off + stride
                    sinceCheck = sinceCheck + 1
                    if sinceCheck >= CHECK_EVERY then
                        flushCounters()
                        if nowMs() >= deadline or tickTotal >= QUANTUM_MAX then
                            S.ri, S.off = ri, off
                            if (nowMs() - S.lastProgMs) > PROGRESS_MS then
                                writeProgress("scanning")
                            end
                            return "yield"
                        end
                    end
                end
                flushCounters()
                -- A candidate straddling the run end was not tested; re-anchor the next run
                -- at its page. On "gap", step past the unreadable page so we cannot loop.
                if reason == "gap" then
                    off = runEnd + PAGE  -- runEnd is page-aligned; skip the failed page
                end
                -- "cap"/"end": leave off as is; the outer loop re-reads from off's page
                -- (<=1 page of overlap) or advances to the next region.
            end
            if nowMs() >= deadline then
                S.ri, S.off = ri, off
                if (nowMs() - S.lastProgMs) > PROGRESS_MS then
                    writeProgress("scanning")
                end
                return "yield"
            end
        end
    end
    S.ri, S.off = ri, off
    writeDone()
    writeProgress("done")
    return "done"
end

-- Setup + timer ----------------------------------------------------------------

-- Same frame-timer channel as AbsruModelProbe. quiet: do not treat a missing timer as
-- a failure (Game.NewUIManager does not exist yet at load time).
local function schedule(delay, step, quiet)
    local manager = nil
    pcall(function() manager = Game and Game.NewUIManager end)
    local addTimer = get(manager, "AddTimerWithFunction")
    if type(addTimer) ~= "function" then
        return false
    end
    local ok, result = pcall(addTimer, manager, delay, 1, function()
        local stepOk, err = pcall(step)
        if not stepOk then
            pcall(writeError, "tick", err)
        end
    end)
    return ok and result ~= false
end

local function ensureSetup()
    local okFfi, ffi = pcall(require, "ffi")
    if not okFfi or type(ffi) ~= "table" then
        return false, "ffi unavailable: " .. tostring(ffi)
    end
    S.ffi = ffi
    -- Own struct/function names so they cannot clash with the game's or the probe's cdefs.
    pcall(ffi.cdef, [[
        typedef struct {
            void*    BaseAddress;
            void*    AllocationBase;
            uint32_t AllocationProtect;
            size_t   RegionSize;
            uint32_t State;
            uint32_t Protect;
            uint32_t Type;
        } AbsruKRMBI;
        size_t VirtualQuery(const void* addr, AbsruKRMBI* buf, size_t len);
        void* GetCurrentProcess(void);
        int ReadProcessMemory(void* proc, const void* base, void* buf, size_t size, size_t* read);
        int BCryptOpenAlgorithmProvider(void** ph, const wchar_t* algId, const wchar_t* impl, uint32_t flags);
        int BCryptSetProperty(void* h, const wchar_t* prop, uint8_t* input, uint32_t cbInput, uint32_t flags);
        int BCryptGetProperty(void* h, const wchar_t* prop, uint8_t* output, uint32_t cbOutput, uint32_t* res, uint32_t flags);
        int BCryptGenerateSymmetricKey(void* alg, void** phKey, uint8_t* keyObj, uint32_t cbKeyObj, uint8_t* secret, uint32_t cbSecret, uint32_t flags);
        int BCryptEncrypt(void* key, uint8_t* input, uint32_t cbInput, void* pad, uint8_t* iv, uint32_t cbIV, uint8_t* output, uint32_t cbOutput, uint32_t* res, uint32_t flags);
        int BCryptDestroyKey(void* key);
    ]])

    local C, err = setupCrypto(ffi)
    if C == nil then
        return false, "bcrypt: " .. tostring(err)
    end
    S.test = bindHotPath(C)

    local okK32, k32 = pcall(ffi.load, "kernel32")
    if not okK32 or k32 == nil then
        k32 = ffi.C
    end
    -- Safe-read plumbing: pseudo-handle (-1) for this process, RPM, and one reusable buffer.
    S.rpm = k32.ReadProcessMemory
    local okProc, proc = pcall(k32.GetCurrentProcess)
    S.proc = okProc and proc or ffi.cast("void*", -1)
    S.buf = ffi.new("uint8_t[?]", BUFCAP)
    S.readN = ffi.new("size_t[1]")
    local okReg, regions, nImage, nPrivate, nMapped = pcall(enumRegions, ffi, k32)
    if not okReg or type(regions) ~= "table" or #regions == 0 then
        return false, "regions: " .. tostring(regions)
    end
    S.regions, S.nImage, S.nPrivate, S.nMapped = regions, nImage, nPrivate, nMapped
    S.ri, S.off = 1, 0
    tryResume()
    S.setupDone = true
    writeProgress(S.resumed and "scanning (resumed)" or "scanning")
    return true
end

local function tick()
    if S.done or S.disabled then
        return
    end
    if not S.setupDone then
        local ok, err = ensureSetup()
        if not ok then
            writeError("setup", err)
            return
        end
        if S.done then  -- resume decided it was already found
            return
        end
        schedule(0, tick)
        return
    end
    local phase = scanQuantum()
    if phase == "yield" then
        schedule(0, tick)
    else
        S.done = true  -- found or done
    end
end

local function arm(by)
    if S.armed or S.disabled or S.done then
        return S.armed
    end
    if not schedule(FIRST_DELAY, tick, by == "start") then
        return false  -- no timer yet; OnPanelOpen retries
    end
    S.armed = true
    S.armedBy = by
    writeFile("key_read_start.txt", table.concat({
        "[AbsruKeyRead] armed",
        "version=" .. tostring(S.version),
        "armed_by=" .. tostring(by),
        "stride=" .. tostring(S.stride) .. " budget_ms=" .. tostring(S.budgetMs),
        "dir=" .. tostring(S.dir),
        "at=" .. tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs()),
        "",
    }, "\n"))
    return true
end

function M.Start(loader, runtimeFixes, version, diag)
    if S.started then
        return not S.disabled
    end
    S.started = true
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.KeyRead then
        S.disabled = true
        return false
    end
    S.version = tostring(version)
    S.stride = math.max(1, math.floor(tonumber(df.KeyReadStride) or 16))
    S.budgetMs = math.max(2, tonumber(df.KeyReadBudgetMs) or 10)

    -- Proven file sink + reader (work at load time, unlike C7.log -- TASK-055/TASK-007).
    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        if type(library.LoadFile) == "function" then
            S.load = library.LoadFile
        end
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/key/"
        end
    end
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        S.disabled = true
        return false
    end
    writeFile("key_read_load.txt", "[AbsruKeyRead] load stride=" .. tostring(S.stride)
        .. " budget_ms=" .. tostring(S.budgetMs) .. " dir=" .. tostring(S.dir)
        .. " at=" .. tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs()) .. "\n")

    -- No frame timer exists at load; arm("start") tries anyway, OnPanelOpen arms later.
    pcall(arm, "start")
    return true
end

-- Fallback: once any UI panel opens, a frame timer exists; arm the scan if Start could not.
function M.OnPanelOpen(component)
    if not S.started or S.disabled or S.done or S.armed then
        return
    end
    pcall(arm, "panel")
end

M.State = S

return M
