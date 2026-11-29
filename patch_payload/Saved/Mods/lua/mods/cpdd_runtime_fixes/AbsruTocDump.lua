-- AbsoluteRU in-game IoStore-TOC dumper (TASK-058, docs/tasks/TASK-058-iostore-toc-dumper.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua returns
-- Enabled = true and TocDump = true. Follow-up to the AES key reader (AbsruKeyRead, TASK-056)
-- and the .usmap dumper (AbsruUsmapDump, TASK-057): the offline pipeline D:\gameDev\c7extract
-- can decrypt the containers (key) and serialise cooked packages (usmap), but the costume
-- container pakchunk9999 ships as an IoStore .ucas with NO .utoc on disk (NetEase never writes
-- it). Without the .utoc (the ChunkId -> offset/length table) CUE4Parse cannot mount the .ucas,
-- so the detailed geometry of all 66 costumes stays unreachable. The .utoc exists only in the
-- memory of the running game, as the parsed FIoStoreTocResource.
--
-- STRATEGY (revised after the TASK-058 calibration run, 2026-11-29):
-- The first run proved strategy A (copy a contiguous blob from the 16-byte "-==-" magic) is
-- WRONG: in memory FIoStoreTocResource is NOT the on-disk file image. The 144-byte Header is a
-- standalone allocation; each section (ChunkIds, OffsetLengths, CompressionBlocks, Metas, ...)
-- is a SEPARATE heap allocation reached through a TArray{Data,Num,Max} pointer inside the
-- resource struct (the blob after the Header only happened to be adjacent to the ChunkIds
-- buffer). So this module implements strategy B: find the resource struct by its TArray
-- signature (two consecutive TArrays whose Num == the header's TocEntryCount), read each
-- section's pointer, copy each section buffer, and re-serialise a byte-correct .utoc in file
-- order. Pointer-following is safe here because NetEase ACE obfuscates GUObjectArray entries
-- (TASK-057) but the plain heap pointers of FProperty/containers read cleanly.
--
-- Offline ground truth used while writing this: pakchunk0 is mounted at the menu and WE HAVE its
-- real .utoc on disk (pakchunk0-Windows.utoc, 638132 b). From it: version=8, metaElemSize=24,
-- CompressionMethod = "Oodle", flags=0x0B (Compressed+Encrypted+Indexed, NOT Signed). pakchunk9999
-- mounts only in-world / in the wardrobe, so the module RE-SCANS on panel opens (TocRescan) until
-- a multi-partition TOC (pakchunk9999 has 19 partitions) is dumped -- one launch still suffices.
--
-- SAFE READS (same discipline as TASK-056/057): LuaJIT pcall does NOT catch SEH access
-- violations, so we never dereference an engine pointer directly. Every read copies the bytes
-- through ReadProcessMemory(GetCurrentProcess(), ...), which RETURNS FALSE on an unmapped /
-- reprotected page instead of faulting. A wrong offset/pointer therefore yields empty or garbage
-- output (detected offline), never a crash. GetCurrentProcess is the pseudo-handle (-1): entirely
-- in-process (own memory, like TASK-055/056), no external access, no injection, ACE untouched.
--
-- Output goes to <Saved>/Mods/logs/toc/ via LuaFunctionLibrary.SaveStringContentToFile:
--   <ContainerId>.utoc      -- the re-serialised TOC bytes (may be mangled by the game file API);
--   <ContainerId>.utoc.hex  -- the same bytes as hex (always written; c7extract rebuilds .utoc from it);
--   toc_methods_<ContainerId>.hex / toc_dirindex_<ContainerId>.hex -- raw section diagnostics;
--   toc_probe.txt           -- every TOC found (valid + rejected, with reason), counts, the struct
--                              address and the per-section pointers it resolved;
--   toc_progress.txt        -- resumable cursor + counters;
--   toc_done.txt / toc_error.txt.
--
-- Constraints (as TASK-050/055/056/057): the game is never launched or written to by this code,
-- every ffi call is wrapped in pcall, there is a hard per-frame budget, and the module stays
-- silent unless TocDump = true.

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local get, nowMs, importSafe, stamp = U.get, U.nowMs, U.importSafe, U.stamp

local M = {}
local S = {
    started = false, disabled = false, armed = false, setupDone = false, done = false,
    budgetMs = 10, waitTries = 0, phase = "wait", pass = 0,
    hits = 0, dumped = 0,
}

local K = {
    FIRST_DELAY = 3,
    WAIT_SEC = 2,
    WAIT_TRIES = 450,
    STEP_SEC = 0,
    PROGRESS_MS = 1500,
    PAGE = 4096,
    SCAN_BUDGET_MS = 6,
    SCAN_CHUNK = 65536,
    -- FIoStoreTocHeader layout (bytes). CUE4Parse IoStore/FIoStoreTocResource.cs is the reader.
    HDR_SIZE = 144,
    MAGIC = "-==--==--==--==-",
    MAGIC_LEN = 16,
    OFF_Version = 16, OFF_TocHeaderSize = 20, OFF_EntryCount = 24, OFF_CompBlkCount = 28,
    OFF_CompBlkSize = 32, OFF_MethodCount = 36, OFF_MethodLen = 40, OFF_CompBlockSize = 44,
    OFF_DirIndexSize = 48, OFF_PartitionCnt = 52, OFF_ContainerId = 56, OFF_EncKeyGuid = 64,
    OFF_Flags = 80, OFF_PerfSeedsCnt = 84, OFF_PartitionSize = 88, OFF_WithoutCnt = 96,
    -- Per-section element strides (bytes).
    CHUNKID_SIZE = 12, OFFLEN_SIZE = 10, COMPBLK_SIZE = 12, SEED_SIZE = 4, METHOD_FILE_LEN = 32,
    META_V8 = 24,   -- FIoStoreTocEntryMeta size for version >= ReplaceIoChunkHashWithIoHash (v8)
    META_OLD = 33,  -- FIoChunkHash(32) + Flags(1) for older versions
    PERFECT_HASH_VER = 4, PERFECT_HASH_OVERFLOW_VER = 5,
    FLAG_COMPRESSED = 1, FLAG_ENCRYPTED = 2, FLAG_SIGNED = 4, FLAG_INDEXED = 8,
    ENTRY_MAX = 20000000, COMPBLK_MAXCNT = 200000000,
    MAX_HITS = 64, MAX_REJECTS = 48,
    -- TArray pointer sanity (plausible user-space heap/image pointer).
    PTR_MIN = 0x10000, PTR_MAX = 0x7FFFFFFFFFFF,
    STRUCT_SLOTS = 14,    -- TArray slots scanned after the ChunkIds member when mapping the struct
    STREAM_HARD_MAX = 1200 * 1024 * 1024, -- never copy more than this for one section
    MULTIPART = 6,        -- partitionCount >= this => treat as the pakchunk9999-class TOC (stop re-scan)
    -- Windows memory constants.
    MEM_COMMIT = 0x1000, MEM_PRIVATE = 0x20000, MEM_MAPPED = 0x40000, MEM_IMAGE = 0x1000000,
    PAGE_GUARD = 0x100, READABLE_BITS = 0xEE, WRITABLE_BITS = 0xCC,
}

local sbyte, schar, floor, format = string.byte, string.char, math.floor, string.format

-- Files ------------------------------------------------------------------------

local function writeFile(name, content)
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        return false
    end
    local ok, result = pcall(S.save, content, S.dir .. name)
    return ok and result ~= false
end

local function stampNow()
    return tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs())
end

local function writeError(where, err)
    S.disabled = true
    S.done = true
    pcall(writeFile, "toc_error.txt",
        "[AbsruTocDump] error at " .. tostring(where) .. ": " .. tostring(err) .. "\n"
        .. "phase=" .. tostring(S.phase) .. " pass=" .. tostring(S.pass)
        .. " hits=" .. tostring(S.hits) .. " dumped=" .. tostring(S.dumped)
        .. " at=" .. stampNow() .. "\n")
end

local HEX2 = {}
for b = 0, 255 do HEX2[b] = format("%02x", b) end

local function toHex(bytes)
    local parts, n = {}, #bytes
    for i = 1, n do parts[i] = HEX2[sbyte(bytes, i)] end
    return table.concat(parts)
end

-- little-endian u32 as a 4-byte string (for patching the output header)
local function u32str(n)
    n = n % 4294967296
    return schar(n % 256, floor(n / 256) % 256, floor(n / 65536) % 256, floor(n / 16777216) % 256)
end

-- FFI safe reads (one-to-one with AbsruUsmapDump) ------------------------------

local function readMem(addr, len)
    if len > S.bufCap then len = S.bufCap end
    local ok = S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.buf), len, S.readN)
    return ok ~= 0 and tonumber(S.readN[0]) == len
end

local function readChunk(addr, want)
    if want > S.scanCap then want = S.scanCap end
    S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.scanBuf), want, S.readN)
    return tonumber(S.readN[0]) or 0
end

local function rU8(o)  return tonumber((S.ffi.cast("uint8_t*", S.buf) + o)[0]) end
local function rU16(o) return tonumber(S.ffi.cast("uint16_t*", S.ffi.cast("uint8_t*", S.buf) + o)[0]) end
local function rU32(o) return tonumber(S.ffi.cast("uint32_t*", S.ffi.cast("uint8_t*", S.buf) + o)[0]) end

-- Read a uint32 at absolute addr (independent copy, so it does not disturb a larger readMem).
local function readU32At(addr)
    if not readMem(addr, 4) then return nil end
    return rU32(0)
end

-- Read a pointer (uint64) at absolute addr as a Lua number (heap/image pointers fit in a double).
local function readPtrAt(addr)
    if not readMem(addr, 8) then return nil end
    local lo = rU32(0)
    local hi = rU32(4)
    return lo + hi * 4294967296
end

local function ptrOk(p)
    return p ~= nil and p >= K.PTR_MIN and p <= K.PTR_MAX and (p % 4) == 0
end

-- Header read + validation. Returns (header|nil, reason). ------------------------
local function readHeader(addr)
    if not readMem(addr, K.HDR_SIZE) then
        return nil, "header unreadable"
    end
    local hdrSize = rU32(K.OFF_TocHeaderSize)
    if hdrSize ~= K.HDR_SIZE then return nil, "TocHeaderSize=" .. tostring(hdrSize) .. " (!=144)" end
    local compBlkSize = rU32(K.OFF_CompBlkSize)
    if compBlkSize ~= 12 then return nil, "CompBlkEntrySize=" .. tostring(compBlkSize) .. " (!=12)" end
    local methodLen = rU32(K.OFF_MethodLen)
    if methodLen ~= 32 then return nil, "MethodNameLen=" .. tostring(methodLen) .. " (!=32)" end
    local entryCount = rU32(K.OFF_EntryCount)
    if entryCount == nil or entryCount < 1 or entryCount > K.ENTRY_MAX then
        return nil, "EntryCount=" .. tostring(entryCount) .. " (out of range)"
    end
    local compBlkCount = rU32(K.OFF_CompBlkCount)
    if compBlkCount == nil or compBlkCount > K.COMPBLK_MAXCNT then
        return nil, "CompBlkCount=" .. tostring(compBlkCount) .. " (out of range)"
    end
    local rawHeader = S.ffi.string(S.buf, K.HDR_SIZE)
    local lo = rU32(K.OFF_ContainerId)
    local hi = rU32(K.OFF_ContainerId + 4)
    local psLo = rU32(K.OFF_PartitionSize)
    local psHi = rU32(K.OFF_PartitionSize + 4)
    return {
        addr = addr, raw = rawHeader,
        version = rU8(K.OFF_Version),
        entryCount = entryCount,
        compBlkCount = compBlkCount,
        methodCount = rU32(K.OFF_MethodCount),
        methodLen = methodLen,
        compBlockSize = rU32(K.OFF_CompBlockSize),
        dirIndexSize = rU32(K.OFF_DirIndexSize),
        partitionCount = rU32(K.OFF_PartitionCnt),
        containerId = format("%08x%08x", hi, lo),
        flags = rU8(K.OFF_Flags),
        perfSeedsCount = rU32(K.OFF_PerfSeedsCnt),
        withoutCount = rU32(K.OFF_WithoutCnt),
        partitionSize = format("%08x%08x", psHi, psLo),
    }
end

local function flagStr(flags)
    flags = flags or 0
    local n = {}
    if floor(flags / K.FLAG_COMPRESSED) % 2 == 1 then n[#n + 1] = "Compressed" end
    if floor(flags / K.FLAG_ENCRYPTED) % 2 == 1 then n[#n + 1] = "Encrypted" end
    if floor(flags / K.FLAG_SIGNED) % 2 == 1 then n[#n + 1] = "Signed" end
    if floor(flags / K.FLAG_INDEXED) % 2 == 1 then n[#n + 1] = "Indexed" end
    return #n > 0 and table.concat(n, "+") or "None"
end

local function metaElemFor(h)
    if S.metaElemOverride ~= nil then return S.metaElemOverride end
    return (h.version or 0) >= 8 and K.META_V8 or K.META_OLD
end

-- Region enumeration (one-to-one with AbsruUsmapDump) --------------------------

local function enumScanRegions(ffi, k32)
    local bit = require("bit")
    local band = bit.band
    local mbi = ffi.new("AbsruTDMBI")
    local size = ffi.sizeof(mbi)
    local addr = ffi.new("uintptr_t", 0)
    local image, private, mapped = {}, {}, {}
    local iters = 0
    while iters < 300000 do
        iters = iters + 1
        if k32.VirtualQuery(ffi.cast("void*", addr), mbi, size) == 0 then break end
        local region = tonumber(mbi.RegionSize)
        if region == nil or region <= 0 then break end
        if mbi.State == K.MEM_COMMIT then
            local protect = mbi.Protect
            local readable = band(protect, K.PAGE_GUARD) == 0 and band(protect, K.READABLE_BITS) ~= 0
            local writable = band(protect, K.WRITABLE_BITS) ~= 0
            if readable and writable and region >= K.HDR_SIZE then
                local entry = { base = ffi.cast("uintptr_t", mbi.BaseAddress), size = region }
                if mbi.Type == K.MEM_IMAGE then entry.cls = "IMAGE"; image[#image + 1] = entry
                elseif mbi.Type == K.MEM_PRIVATE then entry.cls = "PRIVATE"; private[#private + 1] = entry
                elseif mbi.Type == K.MEM_MAPPED then entry.cls = "MAPPED"; mapped[#mapped + 1] = entry end
            end
        end
        local nextAddr = ffi.cast("uintptr_t", mbi.BaseAddress) + mbi.RegionSize
        if nextAddr <= addr then break end
        addr = nextAddr
    end
    return image, private, mapped
end

local function ensureSetup()
    local okFfi, ffi = pcall(require, "ffi")
    if not okFfi or type(ffi) ~= "table" then
        return false, "ffi unavailable: " .. tostring(ffi)
    end
    S.ffi = ffi
    pcall(ffi.cdef, [[
        typedef struct {
            void*    BaseAddress; void* AllocationBase; uint32_t AllocationProtect;
            size_t   RegionSize; uint32_t State; uint32_t Protect; uint32_t Type;
        } AbsruTDMBI;
        size_t VirtualQuery(const void* addr, AbsruTDMBI* buf, size_t len);
        void* GetCurrentProcess(void);
        int ReadProcessMemory(void* proc, const void* base, void* buf, size_t size, size_t* read);
    ]])
    local okK32, k32 = pcall(ffi.load, "kernel32")
    if not okK32 or k32 == nil then k32 = ffi.C end
    S.rpm = k32.ReadProcessMemory
    local okProc, proc = pcall(k32.GetCurrentProcess)
    S.proc = okProc and proc or ffi.cast("void*", -1)
    S.bufCap = 16 * K.PAGE
    S.buf = ffi.new("uint8_t[?]", S.bufCap)
    S.readN = ffi.new("size_t[1]")
    S.scanCap = K.SCAN_CHUNK
    S.scanBuf = ffi.new("uint8_t[?]", S.scanCap)
    S.scanBudgetMs = math.min(tonumber(S.budgetMs) or 10, K.SCAN_BUDGET_MS)
    S.k32 = k32
    return true
end

-- (Re)enumerate memory regions and reset the per-pass scan state. ----------------
local function refreshRegions()
    local okReg, image, private, mapped = pcall(enumScanRegions, S.ffi, S.k32)
    if not okReg or type(image) ~= "table" then
        return false, "regions: " .. tostring(image)
    end
    S.imgRegions, S.privRegions, S.mappedRegions = image, private, mapped or {}
    local combined = {}
    for _, list in ipairs({ private, S.mappedRegions }) do
        for _, entry in ipairs(list) do combined[#combined + 1] = entry end
    end
    S.scanRegions = combined
    if #combined == 0 then return false, "no committed readable+writable PRIVATE/MAPPED regions" end
    S.cands, S.rejects, S.seen = {}, {}, {}
    S.sRi, S.sPos = 1, 0
    return true
end

-- Magic scan -------------------------------------------------------------------

local function recordReject(addr, reason)
    if #S.rejects >= K.MAX_REJECTS then return end
    -- 32 bytes of context at the magic for offline inspection
    local ctx = ""
    if readMem(addr, 32) then
        local p = {}
        for i = 0, 31 do p[#p + 1] = HEX2[rU8(i)] end
        ctx = table.concat(p)
    end
    S.rejects[#S.rejects + 1] = { addr = addr, reason = reason, ctx = ctx }
end

-- Budget-quantised, resumable scan of S.scanRegions for the 16-byte TOC magic. Each hit is
-- validated as an FIoStoreTocHeader; valid ones go to S.cands, rejects (with reason) to S.rejects.
local function scanMagic()
    local needle = K.MAGIC
    local regions = S.scanRegions
    local deadline = nowMs() + S.scanBudgetMs
    local ri, pos = S.sRi, S.sPos
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos < size do
            local chunkAddr = base + pos
            local want = K.SCAN_CHUNK
            if pos + want > size then want = size - pos end
            local got = readChunk(chunkAddr, want)
            if got >= K.MAGIC_LEN then
                local s = S.ffi.string(S.scanBuf, got)
                local from = 1
                while true do
                    local p = s:find(needle, from, true)
                    if p == nil then break end
                    local hitAddr = chunkAddr + (p - 1)
                    local key = tonumber(hitAddr)
                    if not S.seen[key] then
                        S.seen[key] = true
                        S.hits = S.hits + 1
                        local h, reason = readHeader(hitAddr)
                        if h ~= nil then
                            if not S.dumpedIds[h.containerId] then
                                S.cands[#S.cands + 1] = h
                            end
                        else
                            recordReject(hitAddr, reason)
                        end
                    end
                    from = p + 1
                    if #S.cands >= K.MAX_HITS then break end
                end
            end
            if got < want then
                pos = pos + (got > 0 and got or 0) + K.PAGE
            elseif pos + got >= size then
                pos = size
            else
                pos = pos + got - (K.MAGIC_LEN - 1)
            end
            if #S.cands >= K.MAX_HITS then S.sRi, S.sPos = ri, pos; return "ready" end
            if nowMs() >= deadline then S.sRi, S.sPos = ri, pos; return "more" end
        end
        ri = ri + 1
        pos = 0
    end
    S.sRi, S.sPos = ri, pos
    return "ready"
end

-- Struct location -------------------------------------------------------------
-- The FIoStoreTocResource struct holds its sections as consecutive TArray{Data(8),Num(4),Max(4)}
-- members. ChunkIds and ChunkOffsetLengths both have Num == TocEntryCount, so a 32-byte window
-- [ptr0, N, max0, ptr1, N, max1] with both ptrs valid heap addresses is a strong, unique anchor
-- (N is large & distinctive for pakchunk9999). We validate ptr0 points at real ChunkIds (the
-- first id's chunk-type byte is 0..15). Returns the absolute address of the ChunkIds member.

local function looksLikeChunkIds(ptr)
    -- read first 2 FIoChunkId (24 bytes); type byte is at +11 and +23, must be <= 15.
    if not readMem(ptr, 24) then return false end
    local t0 = rU8(11)
    local t1 = rU8(23)
    return t0 ~= nil and t1 ~= nil and t0 <= 15 and t1 <= 15
end

-- Resumable struct scan for header `h` (N = h.entryCount). Saves cursor in S.fRi/S.fPos.
local function scanStruct(h)
    local N = h.entryCount
    local regions = S.scanRegions
    local deadline = nowMs() + S.scanBudgetMs
    local ri, pos = S.fRi, S.fPos
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos < size do
            local chunkAddr = base + pos
            local want = K.SCAN_CHUNK
            if pos + want > size then want = size - pos end
            local got = readChunk(chunkAddr, want)
            local words = floor(got / 4)
            if words >= 8 then
                local u = S.ffi.cast("uint32_t*", S.scanBuf)
                -- iterate 8-byte-aligned word positions w (step 2); need w..w+7 (32 bytes)
                local w = 0
                while w + 8 <= words do
                    local num0 = tonumber(u[w + 2])
                    if num0 == N then
                        local num1 = tonumber(u[w + 6])
                        if num1 == N then
                            local p0 = tonumber(u[w]) + tonumber(u[w + 1]) * 4294967296
                            local p1 = tonumber(u[w + 4]) + tonumber(u[w + 5]) * 4294967296
                            if ptrOk(p0) and ptrOk(p1) and looksLikeChunkIds(p0) then
                                S.fRi, S.fPos = ri, pos
                                return chunkAddr + w * 4, p0, p1
                            end
                        end
                    end
                    w = w + 2
                    if (w % 4096) == 0 and nowMs() >= deadline then
                        S.fRi, S.fPos = ri, pos
                        return "more"
                    end
                end
            end
            if got < want then
                pos = pos + (got > 0 and got or 0) + K.PAGE
            elseif pos + got >= size then
                pos = size
            else
                pos = pos + got - 32
            end
            if nowMs() >= deadline then S.fRi, S.fPos = ri, pos; return "more" end
        end
        ri = ri + 1
        pos = 0
    end
    S.fRi, S.fPos = ri, pos
    return "none"
end

-- Read the TArray members of the struct and map each section by its Num. Returns a plan table:
-- sections in FILE order, each { name, ptr, bytes } (ptr=nil => skip/zero), plus diagnostics.
local function gatherStruct(h, structAddr)
    local N = h.entryCount
    local slots = {}
    for k = 0, K.STRUCT_SLOTS - 1 do
        local base = structAddr + k * 16
        local ptr = readPtrAt(base)
        local num = readU32At(base + 8)
        local max = readU32At(base + 12)
        slots[k] = { ptr = ptr, num = num, max = max, base = base }
    end
    -- Assign by Num, each slot used once. k=0 ChunkIds, k=1 OffsetLengths by position.
    local used = {}
    local function takeByNum(want, afterK)
        if want == nil then return nil end
        for k = (afterK or 0), K.STRUCT_SLOTS - 1 do
            local sl = slots[k]
            if not used[k] and sl.num == want and ptrOk(sl.ptr) then
                used[k] = true
                return sl, k
            end
        end
        return nil
    end
    local info = { structAddr = structAddr, slots = slots }
    local chunkIds = slots[0]; used[0] = true
    local offLens = slots[1]; used[1] = true
    local perfSeeds = (h.perfSeedsCount and h.perfSeedsCount > 0) and takeByNum(h.perfSeedsCount, 2) or nil
    local compBlocks = takeByNum(h.compBlkCount, 2)
    local methods = (h.methodCount and h.methodCount > 0) and takeByNum(h.methodCount, 2) or nil
    local metas = takeByNum(N, 2) -- first Num==N slot after k0/k1
    local dirIndex = (h.dirIndexSize and h.dirIndexSize > 0) and takeByNum(h.dirIndexSize, 2) or nil
    info.chunkIds, info.offLens, info.perfSeeds, info.compBlocks = chunkIds, offLens, perfSeeds, compBlocks
    info.methods, info.metas, info.dirIndex = methods, metas, dirIndex

    local metaElem = metaElemFor(h)
    info.metaElem = metaElem
    -- Build the file-order plan. Each streamed section carries its byte length from the header.
    local plan = {}
    local function addStream(name, slot, bytes)
        if bytes > 0 and slot ~= nil and ptrOk(slot.ptr) then
            plan[#plan + 1] = { name = name, ptr = slot.ptr, bytes = bytes }
            return true
        elseif bytes > 0 then
            info[name .. "Missing"] = true
            return false
        end
        return true
    end
    info.okChunkIds   = addStream("chunkIds", chunkIds, N * K.CHUNKID_SIZE)
    info.okOffLens    = addStream("offLens", offLens, N * K.OFFLEN_SIZE)
    info.okPerfSeeds  = addStream("perfSeeds", perfSeeds, (h.perfSeedsCount or 0) * K.SEED_SIZE)
    -- perfWithout (Num==withoutCount) usually 0 -> skipped; include only if present & nonzero
    if (h.withoutCount or 0) > 0 then
        local pw = takeByNum(h.withoutCount, 2)
        info.okPerfWithout = addStream("perfWithout", pw, h.withoutCount * K.SEED_SIZE)
    end
    info.okCompBlocks = addStream("compBlocks", compBlocks, h.compBlkCount * K.COMPBLK_SIZE)
    -- methods: reconstructed as literal (file wants methodCount * 32-byte ANSI names).
    local methodBytes = {}
    local names = S.methodNames or { "Oodle" }
    for i = 1, (h.methodCount or 0) do
        local nm = names[i] or names[1] or "Oodle"
        nm = tostring(nm):sub(1, K.METHOD_FILE_LEN)
        methodBytes[#methodBytes + 1] = nm .. string.rep("\0", K.METHOD_FILE_LEN - #nm)
    end
    plan[#plan + 1] = { name = "methods", literal = table.concat(methodBytes) }
    info.okMethods = (h.methodCount or 0) == 0 or (methods ~= nil)
    -- signatures: only if Signed (our containers are not); warn if seen.
    if floor((h.flags or 0) / K.FLAG_SIGNED) % 2 == 1 then
        info.signedWarn = true
    end
    info.okMetas = addStream("metas", metas, N * metaElem)
    -- dirIndex: include the in-memory buffer if a Num==dirIndexSize slot was found; also dumped
    -- raw for offline inspection. If absent, the output header's DirectoryIndexSize is zeroed and
    -- the Indexed flag cleared so CUE4Parse mounts by ChunkId (TASK-058 fallback).
    if dirIndex ~= nil and S.includeDirIndex ~= false then
        info.okDirIndex = addStream("dirIndex", dirIndex, h.dirIndexSize)
        info.dirIndexIncluded = info.okDirIndex
    else
        info.dirIndexIncluded = false
    end
    info.plan = plan
    return plan, info
end

-- Dump driver (strategy B) ----------------------------------------------------
-- Streams the planned sections across frames, concatenating them after the (patched) header,
-- then writes <cid>.utoc + .hex. A streamed section is copied in SCAN_CHUNK pieces (hex built
-- incrementally). Returns "more" / "next" / "alldone".
local function dumpStep()
    local h = S.cands[S.dumpIdx]
    if h == nil then return "alldone" end
    if S.dumpState == nil then
        -- resolve the struct for this header (resumable scan)
        local r = scanStruct(h)
        if r == "more" then return "more" end
        if r == "none" then
            -- struct not located: pointers may be obfuscated here, or not yet mounted. Record and
            -- move on; the probe explains. We do NOT fall back to a (wrong) contiguous blob.
            h._structMiss = true
            pcall(writeFile, "toc_nostruct_" .. h.containerId .. ".txt", table.concat({
                "[AbsruTocDump] FIoStoreTocResource struct not found for ContainerId=" .. h.containerId,
                "addr=0x" .. format("%X", tonumber(h.addr) or 0)
                    .. " entryCount=" .. tostring(h.entryCount)
                    .. " partitions=" .. tostring(h.partitionCount),
                "=> either pointers are obfuscated or this container is not fully mounted yet.",
                "at=" .. stampNow(), "",
            }, "\n"))
            S.dumpIdx = S.dumpIdx + 1
            return S.dumpIdx > #S.cands and "alldone" or "next"
        end
        local structAddr, p0, p1 = r, nil, nil
        local plan, info = gatherStruct(h, structAddr)
        h._info = info
        -- dump raw methods / dirIndex pointers for offline diagnostics
        if info.methods ~= nil and ptrOk(info.methods.ptr) then
            if readMem(info.methods.ptr, math.min((h.methodCount or 1) * 8, 256)) then
                local p = {}
                for i = 0, math.min((h.methodCount or 1) * 8, 256) - 1 do p[#p + 1] = HEX2[rU8(i)] end
                pcall(writeFile, "toc_methods_" .. h.containerId .. ".hex",
                    "methodCount=" .. tostring(h.methodCount) .. " (TArray contents, 8b/entry if FName)\n"
                    .. table.concat(p) .. "\n")
            end
        end
        -- output header: patch DirectoryIndexSize / Indexed flag if dirIndex omitted
        local hdr = h.raw
        if not info.dirIndexIncluded then
            hdr = hdr:sub(1, K.OFF_DirIndexSize) .. u32str(0)
                .. hdr:sub(K.OFF_DirIndexSize + 5)
            local newFlags = h.flags or 0
            if floor(newFlags / K.FLAG_INDEXED) % 2 == 1 then newFlags = newFlags - K.FLAG_INDEXED end
            hdr = hdr:sub(1, K.OFF_Flags) .. schar(newFlags % 256) .. hdr:sub(K.OFF_Flags + 2)
        end
        S.dumpState = {
            plan = info.plan, pi = 1, off = 0, rawParts = { hdr }, hexParts = { toHex(hdr) },
            total = #hdr, info = info,
        }
    end
    local st = S.dumpState
    local deadline = nowMs() + S.scanBudgetMs
    while st.pi <= #st.plan do
        local item = st.plan[st.pi]
        if item.literal ~= nil then
            st.rawParts[#st.rawParts + 1] = item.literal
            st.hexParts[#st.hexParts + 1] = toHex(item.literal)
            st.total = st.total + #item.literal
            st.pi = st.pi + 1
            st.off = 0
        else
            local remaining = item.bytes - st.off
            if remaining <= 0 then st.pi = st.pi + 1; st.off = 0
            else
                local want = K.SCAN_CHUNK
                if want > remaining then want = remaining end
                local got = readChunk(item.ptr + st.off, want)
                if got > 0 then
                    local raw = S.ffi.string(S.scanBuf, got)
                    st.rawParts[#st.rawParts + 1] = raw
                    st.hexParts[#st.hexParts + 1] = toHex(raw)
                    st.off = st.off + got
                    st.total = st.total + got
                end
                if got < want then
                    -- hole: buffer shorter than expected; record and move to next section
                    st.info[item.name .. "Short"] = (st.info[item.name .. "Short"] or 0) + 1
                    st.pi = st.pi + 1
                    st.off = 0
                end
            end
        end
        if nowMs() >= deadline then return "more" end
    end
    -- finalize this candidate
    local raw = table.concat(st.rawParts)
    local hex = table.concat(st.hexParts)
    local cid = h.containerId
    pcall(writeFile, cid .. ".utoc.hex", hex .. "\n")
    pcall(writeFile, cid .. ".utoc", raw)
    S.dumped = S.dumped + 1
    S.dumpedIds[cid] = true
    if (h.partitionCount or 0) >= K.MULTIPART then S.gotMultipart = true end
    pcall(writeFile, "toc_dumped_" .. cid .. ".txt", table.concat({
        "[AbsruTocDump] dumped ContainerId=" .. cid .. " (strategy B / pointer-follow)",
        "header=0x" .. format("%X", tonumber(h.addr) or 0)
            .. " struct=0x" .. format("%X", tonumber(st.info.structAddr) or 0),
        "bytes=" .. tostring(st.total) .. " version=" .. tostring(h.version)
            .. " entryCount=" .. tostring(h.entryCount) .. " partitions=" .. tostring(h.partitionCount)
            .. " flags=0x" .. format("%02X", h.flags or 0) .. "(" .. flagStr(h.flags) .. ")",
        "metaElem=" .. tostring(st.info.metaElem)
            .. " dirIndexIncluded=" .. tostring(st.info.dirIndexIncluded),
        "note=if <cid>.utoc is truncated by the game file API, rebuild it from <cid>.utoc.hex offline",
        "done_at=" .. stampNow(), "",
    }, "\n"))
    S.dumpState = nil
    S.dumpIdx = S.dumpIdx + 1
    return S.dumpIdx > #S.cands and "alldone" or "next"
end

-- Probe / progress -------------------------------------------------------------

local function ptrHex(p) return p ~= nil and ("0x" .. format("%X", tonumber(p) or 0)) or "nil" end

local function writeProbe()
    local lines = {
        "[AbsruTocDump] probe  at=" .. stampNow(),
        "version=" .. tostring(S.version) .. " budget_ms=" .. tostring(S.scanBudgetMs)
            .. " pass=" .. tostring(S.pass) .. " dumpAll=" .. tostring(S.dumpAll),
        "regions: PRIVATE=" .. tostring(S.privRegions and #S.privRegions or 0)
            .. " MAPPED=" .. tostring(S.mappedRegions and #S.mappedRegions or 0)
            .. " (IMAGE skipped=" .. tostring(S.imgRegions and #S.imgRegions or 0) .. ")",
        "magic hits=" .. tostring(S.hits) .. " valid=" .. tostring(#(S.cands or {}))
            .. " dumped total=" .. tostring(S.dumped),
        "",
    }
    for i, h in ipairs(S.cands or {}) do
        lines[#lines + 1] = format("TOC #%d  ContainerId=%s  header=0x%X", i, h.containerId,
            tonumber(h.addr) or 0)
        lines[#lines + 1] = format("  version=%d flags=0x%02X(%s) partitions=%d partitionSize=0x%s",
            h.version or -1, h.flags or 0, flagStr(h.flags), h.partitionCount or -1, h.partitionSize)
        lines[#lines + 1] = format("  entryCount=%d compBlkCount=%d methodCount=%d perfSeeds=%d without=%d dirIndexSize=%d",
            h.entryCount, h.compBlkCount, h.methodCount or -1, h.perfSeedsCount or -1,
            h.withoutCount or -1, h.dirIndexSize or -1)
        local info = h._info
        if info ~= nil then
            lines[#lines + 1] = "  struct=" .. ptrHex(info.structAddr) .. " metaElem=" .. tostring(info.metaElem)
            lines[#lines + 1] = "  ptrs: chunkIds=" .. ptrHex(info.chunkIds and info.chunkIds.ptr)
                .. " offLens=" .. ptrHex(info.offLens and info.offLens.ptr)
                .. " perfSeeds=" .. ptrHex(info.perfSeeds and info.perfSeeds.ptr)
                .. " compBlocks=" .. ptrHex(info.compBlocks and info.compBlocks.ptr)
            lines[#lines + 1] = "        methods=" .. ptrHex(info.methods and info.methods.ptr)
                .. " metas=" .. ptrHex(info.metas and info.metas.ptr)
                .. " dirIndex=" .. ptrHex(info.dirIndex and info.dirIndex.ptr)
                .. " dirIndexIncluded=" .. tostring(info.dirIndexIncluded)
            if info.signedWarn then lines[#lines + 1] = "  WARNING: Signed flag set -- signature section not reconstructed" end
        elseif h._structMiss then
            lines[#lines + 1] = "  struct NOT FOUND (pointers obfuscated or not mounted yet)"
        end
        lines[#lines + 1] = ""
    end
    if #(S.rejects or {}) > 0 then
        lines[#lines + 1] = "-- rejected magic hits (reason + 32b context):"
        for _, r in ipairs(S.rejects) do
            lines[#lines + 1] = format("  addr=0x%X  %s  ctx=%s", tonumber(r.addr) or 0, r.reason, r.ctx)
        end
        lines[#lines + 1] = ""
    end
    if #(S.cands or {}) == 0 and #(S.rejects or {}) == 0 then
        lines[#lines + 1] = "(no TOC magic found yet)"
    end
    pcall(writeFile, "toc_probe.txt", table.concat(lines, "\n") .. "\n")
end

local function writeProgress(status)
    pcall(writeFile, "toc_progress.txt", table.concat({
        "[AbsruTocDump] progress",
        "phase=" .. tostring(S.phase) .. " pass=" .. tostring(S.pass) .. " status=" .. tostring(status),
        "magic_hits=" .. tostring(S.hits) .. " valid=" .. tostring(#(S.cands or {}))
            .. " dumped=" .. tostring(S.dumped) .. " gotMultipart=" .. tostring(S.gotMultipart),
        S.dumpState and ("dumping #" .. tostring(S.dumpIdx) .. " item "
            .. tostring(S.dumpState.pi) .. "/" .. tostring(#S.dumpState.plan)
            .. " bytes=" .. tostring(S.dumpState.total)) or "",
        "at=" .. stampNow(), "",
    }, "\n"))
end

local function maybeProgress(status)
    local t = nowMs()
    if S.lastProgress == nil or (t - S.lastProgress) >= K.PROGRESS_MS then
        S.lastProgress = t
        writeProgress(status)
    end
end

local function finishPass()
    writeProbe()
    writeProgress("pass " .. tostring(S.pass) .. " done")
    pcall(writeFile, "toc_done.txt", table.concat({
        "[AbsruTocDump] pass " .. tostring(S.pass) .. " finished",
        "magic_hits=" .. tostring(S.hits) .. " valid=" .. tostring(#(S.cands or {}))
            .. " dumped total=" .. tostring(S.dumped) .. " gotMultipart=" .. tostring(S.gotMultipart),
        "see toc_probe.txt for every TOC + resolved section pointers; <ContainerId>.utoc(.hex) for dumps",
        S.gotMultipart and "pakchunk9999-class (multi-partition) TOC captured."
            or "no multi-partition TOC yet -- open the wardrobe / enter the world so pakchunk9999 mounts; it re-scans.",
        "done_at=" .. stampNow(), "",
    }, "\n"))
end

-- Timer / arming ---------------------------------------------------------------

local function worldUp()
    local mgr = nil
    pcall(function() mgr = Game and Game.NewUIManager end)
    if mgr ~= nil then return true end
    local me = nil
    pcall(function() me = Game and Game.me end)
    return me ~= nil
end

local function schedule(delay, step)
    local manager = nil
    pcall(function() manager = Game and Game.NewUIManager end)
    local addTimer = get(manager, "AddTimerWithFunction")
    if type(addTimer) ~= "function" then return false end
    local ok, result = pcall(addTimer, manager, delay, 1, function()
        local stepOk, err = pcall(step)
        if not stepOk then pcall(writeError, "tick", err) end
    end)
    return ok and result ~= false
end

local function startPass()
    S.pass = S.pass + 1
    local ok, err = refreshRegions()
    if not ok then writeError("regions", err); return false end
    S.phase = "scan"
    S.running = true
    writeProgress("pass " .. tostring(S.pass) .. " scanning for TOC magic")
    return true
end

local function tick()
    if S.disabled then return end
    if S.phase == "wait" then
        if not worldUp() then
            S.waitTries = S.waitTries + 1
            if S.waitTries >= K.WAIT_TRIES then
                writeError("wait", "no frame timer after " .. tostring(S.waitTries) .. " tries")
                return
            end
            schedule(K.WAIT_SEC, tick)
            return
        end
        if not S.setupDone then
            local ok, err = ensureSetup()
            if not ok then writeError("setup", err); return end
            S.setupDone = true
            S.dumpedIds = S.dumpedIds or {}
        end
        if not startPass() then return end
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "scan" then
        local r = scanMagic()
        if r == "more" then
            maybeProgress("scanning region " .. tostring(S.sRi) .. "/" .. tostring(#S.scanRegions)
                .. " valid=" .. tostring(#(S.cands or {})))
            schedule(K.STEP_SEC, tick)
            return
        end
        writeProbe()
        if #(S.cands or {}) == 0 then
            -- nothing new this pass; go idle and wait for a re-scan trigger (panel open)
            finishPass()
            S.phase = "idle"
            S.running = false
            return
        end
        if not S.dumpAll then
            local best, bestI = -1, 1
            for i, h in ipairs(S.cands) do
                if h.entryCount > best then best, bestI = h.entryCount, i end
            end
            S.cands = { S.cands[bestI] }
        end
        S.phase = "dump"
        S.dumpIdx = 1
        S.dumpState = nil
        S.fRi, S.fPos = 1, 0
        writeProgress("dumping " .. tostring(#S.cands) .. " new TOC(s)")
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "dump" then
        local r = dumpStep()
        maybeProgress("dumping")
        if r == "alldone" then
            finishPass()
            S.phase = "idle"
            S.running = false
            return
        end
        if r == "next" then S.fRi, S.fPos = 1, 0 end
        schedule(K.STEP_SEC, tick)
        return
    end
end

local function arm(by)
    if S.armed or S.disabled then return S.armed end
    if not schedule(K.FIRST_DELAY, tick) then return false end
    S.armed = true
    pcall(writeFile, "toc_start.txt", table.concat({
        "[AbsruTocDump] armed", "version=" .. tostring(S.version), "armed_by=" .. tostring(by),
        "dir=" .. tostring(S.dir), "at=" .. stampNow(), "",
    }, "\n"))
    return true
end

-- Re-scan trigger: pakchunk9999 mounts only in-world/wardrobe, so every panel open kicks a new
-- pass (new allocations, new magics) until a multi-partition TOC is captured. Already-dumped
-- ContainerIds are skipped (S.dumpedIds), so re-scans are cheap and never re-dump.
local function rescan()
    if S.disabled or S.running then return end
    if S.gotMultipart and S.rescan ~= true then return end -- stop once pakchunk9999 captured
    if not S.setupDone then return end
    if not startPass() then return end
    schedule(K.STEP_SEC, tick)
end

-- Offline smoke #1: FIoStoreTocHeader round-trip (layout math). -----------------
function M._SmokeHeader()
    local okFfi, ffi = pcall(require, "ffi")
    if not okFfi then return { err = "no ffi" } end
    S.ffi = ffi
    local buf = ffi.new("uint8_t[?]", K.HDR_SIZE)
    S.buf = buf; S.bufCap = K.HDR_SIZE; S.readN = ffi.new("size_t[1]"); S.proc = ffi.cast("void*", -1)
    S.rpm = function(_, src, dst, size, readN)
        ffi.copy(dst, ffi.cast("void*", tonumber(ffi.cast("uintptr_t", src))), size)
        readN[0] = size; return 1
    end
    local function wu8(o, v) (ffi.cast("uint8_t*", buf) + o)[0] = v end
    local function wu32(o, v) ffi.cast("uint32_t*", ffi.cast("uint8_t*", buf) + o)[0] = v end
    for i = 0, K.MAGIC_LEN - 1 do wu8(i, K.MAGIC:byte(i + 1)) end
    wu8(K.OFF_Version, 8)
    wu32(K.OFF_TocHeaderSize, K.HDR_SIZE); wu32(K.OFF_EntryCount, 5050)
    wu32(K.OFF_CompBlkCount, 18407); wu32(K.OFF_CompBlkSize, 12)
    wu32(K.OFF_MethodCount, 1); wu32(K.OFF_MethodLen, 32)
    wu32(K.OFF_CompBlockSize, 65536); wu32(K.OFF_DirIndexSize, 174672); wu32(K.OFF_PartitionCnt, 2)
    wu32(K.OFF_ContainerId, 0x9595e447); wu32(K.OFF_ContainerId + 4, 0x81e4dd3d)
    wu8(K.OFF_Flags, 0x0B)
    wu32(K.OFF_PerfSeedsCnt, 2525); wu32(K.OFF_WithoutCnt, 0)
    local h, reason = readHeader(tonumber(ffi.cast("uintptr_t", buf)))
    if h == nil then return { err = "readHeader rejected: " .. tostring(reason) } end
    return {
        ok = true, containerId = h.containerId, version = h.version, entryCount = h.entryCount,
        flags = h.flags, flagStr = flagStr(h.flags), metaElem = metaElemFor(h),
    }
end

-- Offline smoke #2: synthetic FIoStoreTocResource in ffi memory -> scanStruct + gatherStruct +
-- dumpStep produce a byte-correct .utoc. Exercises the real pointer-follow path on LuaJIT.
function M._SmokeStruct()
    local okFfi, ffi = pcall(require, "ffi")
    if not okFfi then return { err = "no ffi" } end
    S.ffi = ffi
    S.bufCap = 16 * K.PAGE; S.buf = ffi.new("uint8_t[?]", S.bufCap); S.readN = ffi.new("size_t[1]")
    S.scanCap = K.SCAN_CHUNK; S.scanBuf = ffi.new("uint8_t[?]", S.scanCap)
    S.proc = ffi.cast("void*", -1); S.scanBudgetMs = 1000
    S.rpm = function(_, src, dst, size, readN)
        local a = tonumber(ffi.cast("uintptr_t", src))
        -- emulate an unmapped read for address 0 only
        if a == 0 then readN[0] = 0; return 0 end
        ffi.copy(dst, ffi.cast("void*", a), size); readN[0] = size; return 1
    end
    S.methodNames = { "Oodle" }; S.includeDirIndex = true; S.metaElemOverride = nil
    S.dumpedIds = {}
    local keep = {}
    local function alloc(n) local b = ffi.new("uint8_t[?]", n); keep[#keep + 1] = b; return b end
    local function A(b) return tonumber(ffi.cast("uintptr_t", b)) end
    local function wu8(b, o, v) (ffi.cast("uint8_t*", b) + o)[0] = v end
    local function wu32(b, o, v) ffi.cast("uint32_t*", ffi.cast("uint8_t*", b) + o)[0] = v end
    local function wptr(b, o, v) ffi.cast("uint64_t*", ffi.cast("uint8_t*", b) + o)[0] = ffi.cast("uint64_t", v) end

    local N = 3
    local metaElem = K.META_V8
    -- section buffers with recognisable content
    local chunkBuf = alloc(N * 12)
    for i = 0, N - 1 do for j = 0, 11 do wu8(chunkBuf, i * 12 + j, (i * 12 + j) % 251) end; wu8(chunkBuf, i * 12 + 11, 9) end
    local offBuf = alloc(N * 10); for i = 0, N * 10 - 1 do wu8(offBuf, i, (200 + i) % 256) end
    local seedBuf = alloc(2 * 4); for i = 0, 7 do wu8(seedBuf, i, (50 + i) % 256) end
    local compBuf = alloc(4 * 12); for i = 0, 47 do wu8(compBuf, i, (i * 3) % 256) end
    local metaBuf = alloc(N * metaElem); for i = 0, N * metaElem - 1 do wu8(metaBuf, i, (i * 7) % 256) end
    local dirBuf = alloc(16); for i = 0, 15 do wu8(dirBuf, i, (0xA0 + i) % 256) end

    -- header buffer
    local hdr = alloc(K.HDR_SIZE)
    for i = 0, K.MAGIC_LEN - 1 do wu8(hdr, i, K.MAGIC:byte(i + 1)) end
    wu8(hdr, K.OFF_Version, 8)
    wu32(hdr, K.OFF_TocHeaderSize, K.HDR_SIZE); wu32(hdr, K.OFF_EntryCount, N)
    wu32(hdr, K.OFF_CompBlkCount, 4); wu32(hdr, K.OFF_CompBlkSize, 12)
    wu32(hdr, K.OFF_MethodCount, 1); wu32(hdr, K.OFF_MethodLen, 32)
    wu32(hdr, K.OFF_CompBlockSize, 65536); wu32(hdr, K.OFF_DirIndexSize, 16); wu32(hdr, K.OFF_PartitionCnt, 19)
    wu32(hdr, K.OFF_ContainerId, 0xDEADBEEF); wu32(hdr, K.OFF_ContainerId + 4, 0x12345678)
    wu8(hdr, K.OFF_Flags, 0x0B)
    wu32(hdr, K.OFF_PerfSeedsCnt, 2); wu32(hdr, K.OFF_WithoutCnt, 0)

    -- resource struct: consecutive TArray{Data,Num,Max}
    local st = alloc(0x100)
    local function slot(k, ptr, num) wptr(st, k * 16, ptr); wu32(st, k * 16 + 8, num); wu32(st, k * 16 + 12, num) end
    slot(0, A(chunkBuf), N)   -- ChunkIds
    slot(1, A(offBuf), N)     -- OffsetLengths
    slot(2, A(seedBuf), 2)    -- perfSeeds
    slot(3, 0, 0)             -- perfWithout (null)
    slot(4, A(compBuf), 4)    -- compBlocks
    slot(5, A(dirBuf), 16)    -- CompressionMethods? no -- place methods next; dirIndex later
    -- correct: methods Num==1, dirIndex Num==16
    slot(5, A(alloc(8)), 1)   -- methods (FName-ish, Num=1)
    slot(6, A(metaBuf), N)    -- metas (Num==N)
    slot(7, A(dirBuf), 16)    -- dirIndex (Num==dirIndexSize==16)

    -- regions: cover header + struct + buffers in one block so scanStruct finds the struct
    S.privRegions = { { base = A(st), size = 0x100, cls = "PRIVATE" } }
    S.mappedRegions = {}; S.imgRegions = {}
    S.scanRegions = { { base = A(st), size = 0x100, cls = "PRIVATE" } }
    S.cands = { readHeader(A(hdr)) }
    S.rejects = {}; S.seen = {}
    S.dumpIdx = 1; S.dumpState = nil; S.fRi, S.fPos = 1, 0
    S.dir = nil; S.save = nil -- writeFile becomes a no-op; capture bytes directly instead

    -- drive dumpStep to completion, capturing the finalized bytes
    local captured
    local realWrite = S.save
    S.save = function(content, path)
        if path ~= nil and tostring(path):match("%.utoc$") then captured = content end
        return true
    end
    S.dir = "" -- enable writeFile path
    local r, guard = "more", 0
    while r ~= "alldone" and guard < 100000 do r = dumpStep(); guard = guard + 1 end
    S.save = realWrite

    -- expected .utoc = header + chunkIds + offLens + perfSeeds + compBlocks + methods(32) + metas + dirIndex
    local function bytesOf(b, n) return ffi.string(b, n) end
    local methodsOut = "Oodle" .. string.rep("\0", 27)
    local expect = bytesOf(hdr, K.HDR_SIZE) .. bytesOf(chunkBuf, N * 12) .. bytesOf(offBuf, N * 10)
        .. bytesOf(seedBuf, 8) .. bytesOf(compBuf, 48) .. methodsOut .. bytesOf(metaBuf, N * metaElem)
        .. bytesOf(dirBuf, 16)
    local h = S.cands[1]
    return {
        ok = (captured ~= nil),
        match = (captured == expect),
        capturedLen = captured and #captured or 0,
        expectLen = #expect,
        structFound = h._info ~= nil,
        structAddr = h._info and h._info.structAddr,
        dirIncluded = h._info and h._info.dirIndexIncluded,
        _keep = keep,
    }
end

function M.Start(loader, runtimeFixes, version, diag)
    if S.started then return not S.disabled end
    S.started = true
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.TocDump then S.disabled = true; return false end
    S.version = tostring(version)
    S.budgetMs = math.max(2, tonumber(df.TocBudgetMs) or 10)
    S.dumpAll = df.TocDumpAll ~= false
    S.rescanEnabled = df.TocRescan ~= false
    S.includeDirIndex = df.TocDirIndex ~= false
    if type(df.TocMethods) == "table" then S.methodNames = df.TocMethods end
    if type(df.TocMetaElem) == "number" then S.metaElemOverride = df.TocMetaElem end
    S.dumpedIds = {}

    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/toc/"
        end
    end
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then S.disabled = true; return false end
    pcall(writeFile, "toc_load.txt", "[AbsruTocDump] load budget_ms=" .. tostring(S.budgetMs)
        .. " dumpAll=" .. tostring(S.dumpAll) .. " rescan=" .. tostring(S.rescanEnabled)
        .. " dir=" .. tostring(S.dir) .. " at=" .. stampNow() .. "\n")
    pcall(arm, "start")
    return true
end

function M.OnPanelOpen(component)
    if not S.started or S.disabled then return end
    if not S.armed then pcall(arm, "panel"); return end
    if S.rescanEnabled then pcall(rescan) end
end

M.State = S

return M
