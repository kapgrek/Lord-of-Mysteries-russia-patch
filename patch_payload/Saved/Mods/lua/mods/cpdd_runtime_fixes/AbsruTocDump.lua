-- AbsoluteRU in-game IoStore-TOC dumper (TASK-058, docs/tasks/TASK-058-iostore-toc-dumper.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua returns
-- Enabled = true and TocDump = true. It is the follow-up to the AES key reader (AbsruKeyRead,
-- TASK-056) and the .usmap dumper (AbsruUsmapDump, TASK-057): the offline pipeline
-- D:\gameDev\c7extract can decrypt the containers (key) and serialise cooked packages (usmap),
-- but the costume container pakchunk9999 is shipped as an IoStore .ucas with NO .utoc on disk
-- (NetEase never writes it). Without the .utoc (the ChunkId -> offset/length table) CUE4Parse
-- cannot mount the .ucas, so the detailed geometry of all 66 costumes stays unreachable.
--
-- Offline recon (TASK-058) proved the .utoc exists ONLY in the memory of the running game:
-- the .ucas is standard UE-AES (our key decrypts the first block cleanly -> a normal
-- FIoContainerHeader), so when the game mounts the container it builds a plain FIoStoreTocResource
-- on the heap, headed by the FIoStoreTocHeader whose 16-byte magic is "-==--==--==--==-".
--
-- What it does: once a frame timer exists (armed at the main menu -- containers are mounted at
-- startup, the TOC is in memory well before any costume is worn), it
--   1. page-scans every committed readable+writable PRIVATE/MAPPED region for the 16-byte TOC
--      magic (2d 3d 3d 2d x4), budget-quantised per frame so the game never stalls;
--   2. validates each hit as an FIoStoreTocHeader (TocHeaderSize == 144, TocCompressedBlockEntrySize
--      == 12, CompressionMethodNameLength == 32, a sane TocEntryCount) and records ContainerId,
--      the counters, the flags and the address into toc_probe.txt;
--   3. strategy A (priority): the whole .utoc is loaded as ONE contiguous buffer, so it computes
--      the full .utoc byte length from the header counters (all sections 1-9) and copies exactly
--      that many bytes from the magic address = a ready .utoc. ONE in-game run dumps EVERY valid
--      TOC (global, pakchunk0, pakchunk9999, optional, ext); offline we match pakchunk9999 by
--      ContainerId. That is what gives "all 66 costumes in a single launch".
--      Strategy B (TArray reconstruction) is a reserve only (NetEase ACE obfuscates pointers --
--      the usmap GUObjectArray raw-scan returned 0), and is left to the offline / follow-up path;
--      the probe captures what strategy A needs to be verified on the live process.
--
-- SAFE READS (same discipline as TASK-056/057): LuaJIT pcall does NOT catch SEH access
-- violations, so we never dereference an engine pointer directly. Every read copies the bytes
-- through ReadProcessMemory(GetCurrentProcess(), ...), which RETURNS FALSE on an unmapped /
-- reprotected page instead of faulting. A wrong offset therefore yields empty or garbage output
-- (detected offline), never a crash. GetCurrentProcess is the pseudo-handle (-1): entirely
-- in-process (own memory, like TASK-055/056), no external access, no injection, ACE untouched.
--
-- Output goes to <Saved>/Mods/logs/toc/ via LuaFunctionLibrary.SaveStringContentToFile (works at
-- load time, unlike C7.log -- TASK-055/TASK-007):
--   <ContainerId>.utoc      -- the raw TOC bytes (may be mangled by the game file API on a \0);
--   <ContainerId>.utoc.hex  -- the same bytes as hex (always written; c7extract rebuilds .utoc from it);
--   toc_probe.txt           -- every TOC found: ContainerId, counters, flags, address, computed size,
--                              strategy-A continuity verdict -- the first run uses this to tune;
--   toc_progress.txt        -- resumable cursor + counters, rewritten as the scan/dump runs;
--   toc_error.txt           -- any pcall failure (the game keeps running).
--
-- Constraints (as TASK-050/055/056/057): the game is never launched or written to by this code,
-- every ffi call is wrapped in pcall, there is a hard per-frame budget so the game never freezes,
-- and the module stays silent (nothing touched) unless TocDump = true.

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local get, nowMs, importSafe, stamp = U.get, U.nowMs, U.importSafe, U.stamp

local M = {}
local S = {
    started = false, disabled = false, armed = false, setupDone = false, done = false,
    budgetMs = 10, waitTries = 0, phase = "wait",
    hits = 0, dumped = 0,
}

local K = {
    FIRST_DELAY = 3,          -- s before the first arming tick (TOC is in memory at the menu)
    WAIT_SEC = 2,             -- world/menu poll period
    WAIT_TRIES = 450,         -- ~15 min without a frame timer -> give up
    STEP_SEC = 0,             -- yield-and-continue between frame quanta
    PROGRESS_MS = 1500,       -- min wall time between toc_progress.txt rewrites
    PAGE = 4096,
    SCAN_BUDGET_MS = 6,       -- HARD wall budget per quantum; checked every chunk (no lag)
    SCAN_CHUNK = 65536,       -- bytes read per RPM while scanning/copying (one syscall per 64 KB)
    -- FIoStoreTocHeader layout (bytes). CUE4Parse IoStore/FIoStoreTocResource.cs is the reader.
    HDR_SIZE = 144,           -- TocHeaderSize sentinel
    MAGIC = "-==--==--==--==-",-- TocMagic[16] = 2d 3d 3d 2d x4
    MAGIC_LEN = 16,
    OFF_Version       = 16,   -- uint8  EIoStoreTocVersion
    OFF_TocHeaderSize = 20,   -- uint32 == 144
    OFF_EntryCount    = 24,   -- uint32
    OFF_CompBlkCount  = 28,   -- uint32 TocCompressedBlockEntryCount
    OFF_CompBlkSize   = 32,   -- uint32 == 12
    OFF_MethodCount   = 36,   -- uint32 CompressionMethodNameCount
    OFF_MethodLen     = 40,   -- uint32 == 32
    OFF_CompBlockSize = 44,   -- uint32 CompressionBlockSize
    OFF_DirIndexSize  = 48,   -- uint32 DirectoryIndexSize
    OFF_PartitionCnt  = 52,   -- uint32 PartitionCount
    OFF_ContainerId   = 56,   -- uint64
    OFF_EncKeyGuid    = 64,   -- FGuid(16)
    OFF_Flags         = 80,   -- uint8 EIoContainerFlags
    OFF_PerfSeedsCnt  = 84,   -- uint32 TocChunkPerfectHashSeedsCount
    OFF_PartitionSize = 88,   -- uint64
    OFF_WithoutCnt    = 96,   -- uint32 TocChunksWithoutPerfectHashCount
    -- Per-entry section strides.
    CHUNKID_SIZE   = 12,      -- FIoChunkId
    OFFLEN_SIZE    = 10,      -- FIoOffsetAndLength (5 offset + 5 length)
    COMPBLK_SIZE   = 12,      -- FIoStoreTocCompressedBlockEntry
    META_MAX       = 33,      -- max sizeof(FIoStoreTocEntryMeta): FIoChunkHash(32) + Flags(1)
    SIGN_HASH_MAX  = 64,      -- upper bound for a per-block signature hash size (SHA-256/512)
    SHA1_SIZE      = 20,      -- per-compression-block SHA1 in the signature section
    PERFECT_HASH_VER = 4,     -- EIoStoreTocVersion.PerfectHash
    PERFECT_HASH_OVERFLOW_VER = 5, -- EIoStoreTocVersion.PerfectHashWithOverflow
    FLAG_SIGNED    = 4,       -- EIoContainerFlags.Signed
    FLAG_ENCRYPTED = 2,       -- EIoContainerFlags.Encrypted
    FLAG_INDEXED   = 8,       -- EIoContainerFlags.Indexed
    FLAG_COMPRESSED = 1,
    ENTRY_MAX      = 5000000, -- sanity cap on TocEntryCount
    COMPBLK_MAXCNT = 50000000,-- sanity cap on compression block count
    DUMP_PAD       = 4096,    -- safety pad appended to the computed .utoc size
    DUMP_HARD_MAX  = 800 * 1024 * 1024, -- never copy more than this from one magic address
    MAX_HITS       = 64,      -- cap on TOC candidates recorded in one run
    -- Windows memory constants (same as AbsruKeyProbe/AbsruUsmapDump).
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
        .. "phase=" .. tostring(S.phase) .. " hits=" .. tostring(S.hits)
        .. " dumped=" .. tostring(S.dumped) .. " at=" .. stampNow() .. "\n")
end

-- hex lookup (byte -> two lowercase hex chars), built once.
local HEX2 = {}
for b = 0, 255 do HEX2[b] = format("%02x", b) end

local function toHex(bytes)
    local parts, n = {}, #bytes
    for i = 1, n do parts[i] = HEX2[sbyte(bytes, i)] end
    return table.concat(parts)
end

-- FFI safe reads (one-to-one with AbsruUsmapDump) ------------------------------

local function readMem(addr, len)
    if len > S.bufCap then len = S.bufCap end
    local ok = S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.buf), len, S.readN)
    return ok ~= 0 and tonumber(S.readN[0]) == len
end

-- Read `want` bytes at `addr` into the dedicated scan buffer S.scanBuf. RPM copies up to the
-- first unmapped page and returns a partial count, so a hole yields a prefix, not a fault.
local function readChunk(addr, want)
    if want > S.scanCap then want = S.scanCap end
    S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.scanBuf), want, S.readN)
    return tonumber(S.readN[0]) or 0
end

-- Header-field readers over the 144 bytes copied into S.buf by readHeader.
local function hU8(o)  return tonumber((S.ffi.cast("uint8_t*", S.buf) + o)[0]) end
local function hU16(o) return tonumber(S.ffi.cast("uint16_t*", S.ffi.cast("uint8_t*", S.buf) + o)[0]) end
local function hU32(o) return tonumber(S.ffi.cast("uint32_t*", S.ffi.cast("uint8_t*", S.buf) + o)[0]) end
-- 64-bit value as a lowercase 16-hex string (no precision loss, used for ids/filenames).
local function hU64hex(o)
    local lo = hU32(o)
    local hi = hU32(o + 4)
    return format("%08x%08x", hi, lo)
end

-- Read + validate an FIoStoreTocHeader at `addr`. Returns a header table or nil.
local function readHeader(addr)
    if not readMem(addr, K.HDR_SIZE) then
        return nil
    end
    local hdrSize = hU32(K.OFF_TocHeaderSize)
    local entryCount = hU32(K.OFF_EntryCount)
    local compBlkSize = hU32(K.OFF_CompBlkSize)
    local methodLen = hU32(K.OFF_MethodLen)
    if hdrSize ~= K.HDR_SIZE or compBlkSize ~= K.COMPBLK_SIZE or methodLen ~= 32 then
        return nil
    end
    if entryCount == nil or entryCount < 1 or entryCount > K.ENTRY_MAX then
        return nil
    end
    local compBlkCount = hU32(K.OFF_CompBlkCount)
    if compBlkCount == nil or compBlkCount > K.COMPBLK_MAXCNT then
        return nil
    end
    return {
        addr = addr,
        version = hU8(K.OFF_Version),
        entryCount = entryCount,
        compBlkCount = compBlkCount,
        methodCount = hU32(K.OFF_MethodCount),
        methodLen = methodLen,
        compBlockSize = hU32(K.OFF_CompBlockSize),
        dirIndexSize = hU32(K.OFF_DirIndexSize),
        partitionCount = hU32(K.OFF_PartitionCnt),
        containerId = hU64hex(K.OFF_ContainerId),
        flags = hU8(K.OFF_Flags),
        perfSeedsCount = hU32(K.OFF_PerfSeedsCnt),
        withoutCount = hU32(K.OFF_WithoutCnt),
        partitionSize = hU64hex(K.OFF_PartitionSize),
    }
end

-- Full .utoc byte length from the header counters, using the MAXIMAL interpretation of every
-- size-ambiguous section (perfect-hash arrays always counted, meta = 33, signature section sized
-- with the upper-bound hash size). Over-estimating is SAFE for strategy A: a contiguous copy that
-- is longer than the real file simply carries harmless trailing bytes, while under-estimating would
-- truncate the DirectoryIndex. A version-accurate "tight" size is reported separately in the probe.
-- Returns dumpSize (what we copy) and a per-section breakdown table.
local function computeSizes(h, addr)
    local sec = {}
    local off = K.HDR_SIZE
    sec.header = K.HDR_SIZE
    sec.chunkIds = h.entryCount * K.CHUNKID_SIZE;      off = off + sec.chunkIds
    sec.offLens = h.entryCount * K.OFFLEN_SIZE;        off = off + sec.offLens
    -- Perfect-hash section (present for version >= PerfectHash). Count both arrays (max case).
    local seeds = h.perfSeedsCount or 0
    local without = h.withoutCount or 0
    if (h.version or 0) < K.PERFECT_HASH_VER then
        seeds, without = 0, 0
    elseif (h.version or 0) < K.PERFECT_HASH_OVERFLOW_VER then
        without = 0 -- only seeds present at exactly PerfectHash
    end
    sec.perfSeeds = seeds * 4;                          off = off + sec.perfSeeds
    sec.perfWithout = without * 4;                      off = off + sec.perfWithout
    sec.compBlocks = h.compBlkCount * K.COMPBLK_SIZE;   off = off + sec.compBlocks
    sec.methods = (h.methodCount or 0) * (h.methodLen or 32); off = off + sec.methods
    -- Signature section (only when Signed). Try to read the real hashSize dword at this offset;
    -- fall back to the upper bound if unreadable so the estimate stays an over-estimate.
    local signExtra = 0
    sec.signedAt = off
    if floor((h.flags or 0) / K.FLAG_SIGNED) % 2 == 1 then
        local hashSize
        if readMem(addr + off, 4) then hashSize = hU32(0) end
        if hashSize == nil or hashSize <= 0 or hashSize > K.SIGN_HASH_MAX then
            hashSize = K.SIGN_HASH_MAX
            sec.signHashNote = "unread/oob -> upper bound " .. K.SIGN_HASH_MAX
        end
        sec.signHashSize = hashSize
        signExtra = 4 + 2 * hashSize + h.compBlkCount * K.SHA1_SIZE
    end
    sec.signatures = signExtra;                         off = off + signExtra
    sec.metas = h.entryCount * K.META_MAX;              off = off + sec.metas
    sec.dirIndex = h.dirIndexSize or 0;                 off = off + sec.dirIndex
    sec.tight = off -- without the pad
    local dumpSize = off + K.DUMP_PAD
    if dumpSize > K.DUMP_HARD_MAX then dumpSize = K.DUMP_HARD_MAX end
    return dumpSize, sec
end

-- Strategy-A continuity verdict: the bytes right after the header must be ChunkIds, i.e. every
-- 12th byte (the chunk-type at FIoChunkId+11) is a valid chunk type (0..15). Reads the first few
-- ids at the live address; a clean run is strong evidence the .utoc image is laid out contiguously.
local function continuityVerdict(addr, entryCount)
    local checks = math.min(entryCount, 8)
    if checks < 1 then return "no-entries", 0 end
    local okTypes = 0
    for i = 0, checks - 1 do
        local base = addr + K.HDR_SIZE + i * K.CHUNKID_SIZE
        if not readMem(base, K.CHUNKID_SIZE) then
            return "chunkid-unread@" .. i, okTypes
        end
        local t = hU8(11)
        if t ~= nil and t <= 15 then okTypes = okTypes + 1 end
    end
    if okTypes == checks then
        return "continuous (chunk-types ok x" .. checks .. ")", okTypes
    end
    return "doubtful (chunk-types ok " .. okTypes .. "/" .. checks .. ")", okTypes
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
        if k32.VirtualQuery(ffi.cast("void*", addr), mbi, size) == 0 then
            break
        end
        local region = tonumber(mbi.RegionSize)
        if region == nil or region <= 0 then
            break
        end
        if mbi.State == K.MEM_COMMIT then
            local protect = mbi.Protect
            local readable = band(protect, K.PAGE_GUARD) == 0 and band(protect, K.READABLE_BITS) ~= 0
            local writable = band(protect, K.WRITABLE_BITS) ~= 0
            -- The TOC buffer lives on the HEAP (MEM_PRIVATE RW) or in a MEM_MAPPED section heap,
            -- not in the exe image. Collect committed writable PRIVATE and MAPPED regions.
            if readable and writable and region >= K.HDR_SIZE then
                local entry = { base = ffi.cast("uintptr_t", mbi.BaseAddress), size = region }
                if mbi.Type == K.MEM_IMAGE then
                    entry.cls = "IMAGE"; image[#image + 1] = entry
                elseif mbi.Type == K.MEM_PRIVATE then
                    entry.cls = "PRIVATE"; private[#private + 1] = entry
                elseif mbi.Type == K.MEM_MAPPED then
                    entry.cls = "MAPPED"; mapped[#mapped + 1] = entry
                end
            end
        end
        local nextAddr = ffi.cast("uintptr_t", mbi.BaseAddress) + mbi.RegionSize
        if nextAddr <= addr then
            break
        end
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
            void*    BaseAddress;
            void*    AllocationBase;
            uint32_t AllocationProtect;
            size_t   RegionSize;
            uint32_t State;
            uint32_t Protect;
            uint32_t Type;
        } AbsruTDMBI;
        size_t VirtualQuery(const void* addr, AbsruTDMBI* buf, size_t len);
        void* GetCurrentProcess(void);
        int ReadProcessMemory(void* proc, const void* base, void* buf, size_t size, size_t* read);
    ]])

    local okK32, k32 = pcall(ffi.load, "kernel32")
    if not okK32 or k32 == nil then
        k32 = ffi.C
    end
    S.rpm = k32.ReadProcessMemory
    local okProc, proc = pcall(k32.GetCurrentProcess)
    S.proc = okProc and proc or ffi.cast("void*", -1)
    S.bufCap = 16 * K.PAGE
    S.buf = ffi.new("uint8_t[?]", S.bufCap)
    S.readN = ffi.new("size_t[1]")
    S.scanCap = K.SCAN_CHUNK
    S.scanBuf = ffi.new("uint8_t[?]", S.scanCap)
    S.scanBudgetMs = math.min(tonumber(S.budgetMs) or 10, K.SCAN_BUDGET_MS)

    local okReg, image, private, mapped = pcall(enumScanRegions, ffi, k32)
    if not okReg or type(image) ~= "table" then
        return false, "regions: " .. tostring(image)
    end
    S.imgRegions, S.privRegions, S.mappedRegions = image, private, mapped or {}
    -- Scan PRIVATE + MAPPED (the heap and section heaps), per TASK-058.
    local combined = {}
    for _, list in ipairs({ private, S.mappedRegions }) do
        for _, entry in ipairs(list) do combined[#combined + 1] = entry end
    end
    S.scanRegions = combined
    if #combined == 0 then
        return false, "no committed readable+writable PRIVATE/MAPPED regions"
    end
    S.cands = {}
    S.seen = {}
    S.sRi, S.sPos = 1, 0
    S.setupDone = true
    return true
end

-- Magic scan -------------------------------------------------------------------

-- Budget-quantised, resumable scan of S.scanRegions for the 16-byte TOC magic. Each hit is
-- validated as an FIoStoreTocHeader; valid candidates (deduped by address) are pushed to S.cands.
-- Returns "ready" when the regions are exhausted (or MAX_HITS reached) and "more" on a budget yield.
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
                        local okH, h = pcall(readHeader, hitAddr)
                        if okH and type(h) == "table" then
                            S.cands[#S.cands + 1] = h
                        end
                    end
                    from = p + 1
                    if #S.cands >= K.MAX_HITS then break end
                end
            end
            -- advance with a MAGIC_LEN-1 overlap so a magic straddling a chunk boundary is caught.
            if got < want then
                pos = pos + (got > 0 and got or 0) + K.PAGE
            elseif pos + got >= size then
                pos = size
            else
                pos = pos + got - (K.MAGIC_LEN - 1)
            end
            if #S.cands >= K.MAX_HITS then
                S.sRi, S.sPos = ri, pos
                return "ready"
            end
            if nowMs() >= deadline then
                S.sRi, S.sPos = ri, pos
                return "more"
            end
        end
        ri = ri + 1
        pos = 0
    end
    S.sRi, S.sPos = ri, pos
    return "ready"
end

-- Probe ------------------------------------------------------------------------

local function flagList(flags)
    flags = flags or 0
    local names = {}
    if floor(flags / K.FLAG_COMPRESSED) % 2 == 1 then names[#names + 1] = "Compressed" end
    if floor(flags / K.FLAG_ENCRYPTED) % 2 == 1 then names[#names + 1] = "Encrypted" end
    if floor(flags / K.FLAG_SIGNED) % 2 == 1 then names[#names + 1] = "Signed" end
    if floor(flags / K.FLAG_INDEXED) % 2 == 1 then names[#names + 1] = "Indexed" end
    return #names > 0 and table.concat(names, "+") or "None"
end

local function writeProbe()
    local lines = {
        "[AbsruTocDump] probe  at=" .. stampNow(),
        "version=" .. tostring(S.version) .. " budget_ms=" .. tostring(S.scanBudgetMs)
            .. " dumpAll=" .. tostring(S.dumpAll),
        "regions scanned: PRIVATE=" .. tostring(S.privRegions and #S.privRegions or 0)
            .. " MAPPED=" .. tostring(S.mappedRegions and #S.mappedRegions or 0)
            .. " (IMAGE skipped=" .. tostring(S.imgRegions and #S.imgRegions or 0) .. ")",
        "magic hits=" .. tostring(S.hits) .. " valid headers=" .. tostring(#(S.cands or {})),
        "",
    }
    for i, h in ipairs(S.cands or {}) do
        local dumpSize, sec = computeSizes(h, h.addr)
        local verdict, okTypes = continuityVerdict(h.addr, h.entryCount)
        h._dumpSize = dumpSize
        lines[#lines + 1] = format("TOC #%d  ContainerId=%s  addr=0x%X", i, h.containerId,
            tonumber(h.addr) or 0)
        lines[#lines + 1] = format("  version=%d flags=0x%02X(%s) partitions=%d partitionSize=0x%s",
            h.version or -1, h.flags or 0, flagList(h.flags), h.partitionCount or -1, h.partitionSize)
        lines[#lines + 1] = format("  entryCount=%d compBlkCount=%d methodCount=%d compBlockSize=%d dirIndexSize=%d",
            h.entryCount, h.compBlkCount, h.methodCount or -1, h.compBlockSize or -1, h.dirIndexSize or -1)
        lines[#lines + 1] = format("  perfSeedsCount=%d withoutHashCount=%d",
            h.perfSeedsCount or -1, h.withoutCount or -1)
        lines[#lines + 1] = format("  sections: header=%d chunkIds=%d offLens=%d perfSeeds=%d perfWithout=%d",
            sec.header, sec.chunkIds, sec.offLens, sec.perfSeeds, sec.perfWithout)
        lines[#lines + 1] = format("            compBlocks=%d methods=%d signatures=%d metas(max)=%d dirIndex=%d",
            sec.compBlocks, sec.methods, sec.signatures, sec.metas, sec.dirIndex)
        if sec.signHashSize ~= nil then
            lines[#lines + 1] = "            signHashSize=" .. tostring(sec.signHashSize)
                .. (sec.signHashNote and (" (" .. sec.signHashNote .. ")") or "")
        end
        lines[#lines + 1] = format("  tightSize=%d dumpSize(max+pad)=%d", sec.tight, dumpSize)
        lines[#lines + 1] = "  strategy-A verdict: " .. verdict
        lines[#lines + 1] = ""
    end
    if #(S.cands or {}) == 0 then
        lines[#lines + 1] = "(no valid FIoStoreTocHeader found yet)"
    end
    pcall(writeFile, "toc_probe.txt", table.concat(lines, "\n") .. "\n")
end

local function writeProgress(status)
    pcall(writeFile, "toc_progress.txt", table.concat({
        "[AbsruTocDump] progress",
        "phase=" .. tostring(S.phase) .. " status=" .. tostring(status),
        "magic_hits=" .. tostring(S.hits) .. " valid=" .. tostring(#(S.cands or {}))
            .. " dumped=" .. tostring(S.dumped),
        S.dumpIdx and ("dumping #" .. tostring(S.dumpIdx) .. " copied="
            .. tostring(S.dumpCopied or 0) .. "/" .. tostring(S.dumpTotal or 0)) or "",
        "at=" .. stampNow(),
        "",
    }, "\n"))
end

local function maybeProgress(status)
    local t = nowMs()
    if S.lastProgress == nil or (t - S.lastProgress) >= K.PROGRESS_MS then
        S.lastProgress = t
        writeProgress(status)
    end
end

-- Dump (strategy A: contiguous copy) -------------------------------------------

-- Copy one candidate's .utoc image across frames. Reads SCAN_CHUNK bytes at a time from the magic
-- address into rawParts/hexParts (hex built incrementally so the conversion is frame-budgeted too).
-- Returns "done" when the whole dumpSize is copied (or a memory hole ends it) and "more" otherwise.
local function dumpStep()
    local h = S.cands[S.dumpIdx]
    if h == nil then
        return "done"
    end
    if S.dumpTotal == nil then
        S.dumpTotal = h._dumpSize or (select(1, computeSizes(h, h.addr)))
        S.dumpCopied = 0
        S.rawParts = {}
        S.hexParts = {}
        S.dumpHole = false
    end
    local deadline = nowMs() + S.scanBudgetMs
    while S.dumpCopied < S.dumpTotal do
        local remaining = S.dumpTotal - S.dumpCopied
        local want = K.SCAN_CHUNK
        if want > remaining then want = remaining end
        local got = readChunk(h.addr + S.dumpCopied, want)
        if got > 0 then
            local raw = S.ffi.string(S.scanBuf, got)
            S.rawParts[#S.rawParts + 1] = raw
            S.hexParts[#S.hexParts + 1] = toHex(raw)
            S.dumpCopied = S.dumpCopied + got
        end
        if got < want then
            -- hit an unmapped page: the mapped image ends here. Stop (we copied all that exists).
            S.dumpHole = true
            break
        end
        if nowMs() >= deadline then
            return "more"
        end
    end
    -- finalize this candidate
    local raw = table.concat(S.rawParts)
    local hex = table.concat(S.hexParts)
    local cid = h.containerId
    pcall(writeFile, cid .. ".utoc.hex", hex .. "\n")
    pcall(writeFile, cid .. ".utoc", raw)
    S.dumped = S.dumped + 1
    pcall(writeFile, "toc_dumped_" .. cid .. ".txt", table.concat({
        "[AbsruTocDump] dumped ContainerId=" .. cid,
        "addr=0x" .. format("%X", tonumber(h.addr) or 0),
        "bytes_copied=" .. tostring(S.dumpCopied) .. " requested=" .. tostring(S.dumpTotal)
            .. (S.dumpHole and " (stopped at a memory hole -> image may be shorter than estimate)" or ""),
        "version=" .. tostring(h.version) .. " entryCount=" .. tostring(h.entryCount)
            .. " flags=0x" .. format("%02X", h.flags or 0) .. "(" .. flagList(h.flags) .. ")",
        "note=if <cid>.utoc is truncated by the game file API, rebuild it from <cid>.utoc.hex offline",
        "done_at=" .. stampNow(),
        "",
    }, "\n"))
    -- reset per-candidate state and advance
    S.rawParts, S.hexParts = nil, nil
    S.dumpTotal, S.dumpCopied, S.dumpHole = nil, nil, nil
    S.dumpIdx = S.dumpIdx + 1
    return S.dumpIdx > #S.cands and "alldone" or "next"
end

local function finish()
    writeProbe()
    writeProgress("done")
    pcall(writeFile, "toc_done.txt", table.concat({
        "[AbsruTocDump] finished",
        "magic_hits=" .. tostring(S.hits) .. " valid_headers=" .. tostring(#(S.cands or {}))
            .. " dumped=" .. tostring(S.dumped),
        "see toc_probe.txt for every TOC; <ContainerId>.utoc(.hex) for the dumped images",
        "done_at=" .. stampNow(),
        "",
    }, "\n"))
    S.phase = "done"
    S.done = true
end

-- Timer / arming (same channel as AbsruUsmapDump / AbsruKeyRead) ----------------

local function worldUp()
    -- A frame timer needs NewUIManager; the main menu is enough (TOC is mounted before it).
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

local function tick()
    if S.done or S.disabled then
        return
    end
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
        S.phase = "setup"
    end
    if not S.setupDone then
        local ok, err = ensureSetup()
        if not ok then
            writeError("setup", err)
            return
        end
        S.phase = "scan"
        writeProgress("setup done, scanning for TOC magic")
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "scan" then
        local r = scanMagic()
        if r == "more" then
            maybeProgress("scanning magic region " .. tostring(S.sRi)
                .. "/" .. tostring(#S.scanRegions) .. " valid=" .. tostring(#(S.cands or {})))
            schedule(K.STEP_SEC, tick)
            return
        end
        -- scan complete
        writeProbe()
        if #(S.cands or {}) == 0 then
            writeError("scan", "no valid FIoStoreTocHeader found (magic_hits="
                .. tostring(S.hits) .. ")")
            return
        end
        S.phase = "dump"
        S.dumpIdx = 1
        if not S.dumpAll then
            -- without TocDumpAll, keep only the largest-entryCount TOC (pakchunk9999 is the big one)
            local best, bestI = -1, 1
            for i, h in ipairs(S.cands) do
                if h.entryCount > best then best, bestI = h.entryCount, i end
            end
            S.cands = { S.cands[bestI] }
        end
        writeProgress("scan done, dumping " .. tostring(#S.cands) .. " TOC(s)")
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "dump" then
        local r = dumpStep()
        maybeProgress("dumping")
        if r == "alldone" then
            finish()
        else
            schedule(K.STEP_SEC, tick)
        end
        return
    end
end

local function arm(by)
    if S.armed or S.disabled or S.done then
        return S.armed
    end
    if not schedule(K.FIRST_DELAY, tick) then
        return false
    end
    S.armed = true
    pcall(writeFile, "toc_start.txt", table.concat({
        "[AbsruTocDump] armed",
        "version=" .. tostring(S.version),
        "armed_by=" .. tostring(by),
        "dir=" .. tostring(S.dir),
        "at=" .. stampNow(),
        "",
    }, "\n"))
    return true
end

-- Offline smoke: serialise an FIoStoreTocHeader into a byte string and read it back through the
-- same header-field logic, so the layout math is exercised on LuaJIT without the game. Returns a
-- table the smoke script asserts on. No ffi memory scan -- builds the header in an ffi buffer and
-- points S.buf-style readers at it.
function M._SmokeHeader()
    local okFfi, ffi = pcall(require, "ffi")
    if not okFfi then return { err = "no ffi" } end
    S.ffi = ffi
    local buf = ffi.new("uint8_t[?]", K.HDR_SIZE)
    S.buf = buf
    S.bufCap = K.HDR_SIZE
    S.readN = ffi.new("size_t[1]")
    S.proc = ffi.cast("void*", -1)
    -- fake RPM that copies from our buffer by absolute address == buffer address
    local base = tonumber(ffi.cast("uintptr_t", buf))
    S.rpm = function(_, src, dst, size, readN)
        local srcA = tonumber(ffi.cast("uintptr_t", src))
        ffi.copy(dst, ffi.cast("void*", srcA), size)
        readN[0] = size
        return 1
    end
    local function wu8(o, v) (ffi.cast("uint8_t*", buf) + o)[0] = v end
    local function wu32(o, v) ffi.cast("uint32_t*", ffi.cast("uint8_t*", buf) + o)[0] = v end
    local function wu64(o, lo, hi)
        ffi.cast("uint32_t*", ffi.cast("uint8_t*", buf) + o)[0] = lo
        ffi.cast("uint32_t*", ffi.cast("uint8_t*", buf) + o + 4)[0] = hi
    end
    for i = 0, K.MAGIC_LEN - 1 do wu8(i, K.MAGIC:byte(i + 1)) end
    wu8(K.OFF_Version, 8)
    wu32(K.OFF_TocHeaderSize, K.HDR_SIZE)
    wu32(K.OFF_EntryCount, 1000)
    wu32(K.OFF_CompBlkCount, 500)
    wu32(K.OFF_CompBlkSize, 12)
    wu32(K.OFF_MethodCount, 1)
    wu32(K.OFF_MethodLen, 32)
    wu32(K.OFF_CompBlockSize, 65536)
    wu32(K.OFF_DirIndexSize, 4096)
    wu32(K.OFF_PartitionCnt, 19)
    wu64(K.OFF_ContainerId, 0x11223344, 0xAABBCCDD)
    wu8(K.OFF_Flags, K.FLAG_ENCRYPTED + K.FLAG_INDEXED)
    wu32(K.OFF_PerfSeedsCnt, 100)
    wu64(K.OFF_PartitionSize, 0, 1)
    wu32(K.OFF_WithoutCnt, 10)
    local h = readHeader(base)
    if h == nil then return { err = "readHeader rejected a valid header" } end
    local dumpSize, sec = computeSizes(h, base)
    return {
        ok = true,
        containerId = h.containerId, version = h.version, entryCount = h.entryCount,
        flags = h.flags, flagStr = flagList(h.flags), partitionSize = h.partitionSize,
        tight = sec.tight, dumpSize = dumpSize, sections = sec,
    }
end

function M.Start(loader, runtimeFixes, version, diag)
    if S.started then
        return not S.disabled
    end
    S.started = true
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.TocDump then
        S.disabled = true
        return false
    end
    S.version = tostring(version)
    S.budgetMs = math.max(2, tonumber(df.TocBudgetMs) or 10)
    S.dumpAll = df.TocDumpAll ~= false -- default true: one launch dumps every valid TOC

    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/toc/"
        end
    end
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        S.disabled = true
        return false
    end
    pcall(writeFile, "toc_load.txt", "[AbsruTocDump] load budget_ms=" .. tostring(S.budgetMs)
        .. " dumpAll=" .. tostring(S.dumpAll) .. " dir=" .. tostring(S.dir)
        .. " at=" .. stampNow() .. "\n")

    -- No frame timer exists at load; arm("start") tries anyway, OnPanelOpen arms later.
    pcall(arm, "start")
    return true
end

-- Fallback: once any UI panel opens, a frame timer exists; arm if Start could not.
function M.OnPanelOpen(component)
    if not S.started or S.disabled or S.done or S.armed then
        return
    end
    pcall(arm, "panel")
end

M.State = S

return M
