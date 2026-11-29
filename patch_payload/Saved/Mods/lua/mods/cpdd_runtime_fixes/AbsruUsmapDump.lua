-- AbsoluteRU in-game .usmap dumper (TASK-057, docs/tasks/TASK-057-usmap-dumper.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and UsmapDump = true. It is the follow-up to the AES key
-- reader (AbsruKeyRead, TASK-056): the offline pipeline D:\gameDev\c7extract can now
-- decrypt the containers, but the cooked packages use UE5 unversioned properties, so
-- CUE4Parse cannot serialise them without a .usmap mappings file. There is no public
-- usmap and none inside the game, and the usual generators (Dumper-7 / UE4SS) inject
-- into the process -- which risks an ACE ban and is forbidden. The only safe path is to
-- build the usmap from INSIDE the game's own Lua runtime (slua-unreal, LuaJIT), walking
-- the engine's UObject reflection the way Dumper-7 does, but with no external access.
--
-- What it does: once the UObject world is up (armed later than the key reader -- the
-- reflection needs a live class registry, so we wait for the player / a UI panel), it
--   1. anchors on a handful of slua objects whose names we already know (import(...),
--      tostring() exposes their C++ address in slua), to calibrate the FName decoder and
--      to recognise GNames / GUObjectArray by structural validation (no fragile AOB);
--   2. walks GUObjectArray, collecting every UStruct (UClass / UScriptStruct) and UEnum;
--   3. for each UStruct reads SuperStruct and its own FProperties (ChildProperties linked
--      list) with their usmap property type (and inner types for Array/Set/Map/Enum/Byte/
--      Struct/Optional); for each UEnum reads its (name, value) pairs;
--   4. serialises a UE5 .usmap (version 4 ExplicitEnumValues, compression None) exactly as
--      CUE4Parse's UsmapParser reads it, and writes it to <Saved>/Mods/logs/usmap/.
--
-- SAFE READS (same discipline as TASK-056): LuaJIT pcall does NOT catch SEH access
-- violations, so we never dereference an engine pointer directly. Every read copies the
-- bytes through ReadProcessMemory(GetCurrentProcess(), ...), which RETURNS FALSE on an
-- unmapped/reprotected page instead of faulting. A wrong offset therefore yields empty or
-- garbage output (detected offline), never a crash. GetCurrentProcess is the pseudo-handle
-- (-1): entirely in-process (own memory, like TASK-055/056), no external access, ACE untouched.
--
-- Output goes to <Saved>/Mods/logs/usmap/ via LuaFunctionLibrary.SaveStringContentToFile
-- (works at load time, unlike C7.log -- TASK-055/TASK-007):
--   C7.usmap          -- the mappings file (raw bytes; may be mangled by the game's file API);
--   C7.usmap.hex      -- the same bytes as hex (always written; c7extract rebuilds .usmap from it);
--   usmap_probe.txt   -- what the reflection resolved (anchors, GNames/GUObjectArray, offsets,
--                        counts) -- the first in-game run uses this to tune, like TASK-055->056;
--   usmap_progress.txt-- resumable cursor + counters, rewritten as the walk runs;
--   usmap_error.txt   -- any pcall failure (the game keeps running).
--
-- The UE5.7 reflection offsets live in K.OFF and can be overridden from absoluteru_dev.lua
-- (UsmapOffsets = { ... }) so the layout can be tuned from a probe run without a rebuild.
--
-- Constraints (as TASK-050/055/056): the game is never launched or written to by this code,
-- every engine/ffi call is wrapped in pcall, there is a hard per-frame budget so the game
-- never freezes, and the module stays silent (nothing touched) unless UsmapDump = true.

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local warn, get, nowMs, importSafe, stamp = U.warn, U.get, U.nowMs, U.importSafe, U.stamp
local callMethod, objectName, className = U.callMethod, U.objectName, U.className

local M = {}
local S = {
    started = false, disabled = false, armed = false, setupDone = false, done = false,
    budgetMs = 10, waitTries = 0, phase = "wait", cursor = 0,
    names = 0, enums = 0, structs = 0, objScanned = 0,
}

-- Constants + UE5.7 reflection offsets in one table: the main chunk keeps few top-level
-- locals, and absoluteru_dev.lua can override OFF without a rebuild (TASK-057 probe loop).
local K = {
    FIRST_DELAY = 3,          -- s before the first arming tick (later than the key reader)
    WAIT_SEC = 2,             -- player / world poll period
    WAIT_TRIES = 450,         -- ~15 min without a live world -> give up
    STEP_SEC = 0,             -- yield-and-continue between frame quanta
    PROGRESS_MS = 1500,       -- min wall time between usmap_progress.txt rewrites
    CHECK_EVERY = 64,         -- objects between wall-clock checks inside a quantum
    PAGE = 4096,
    SCAN_BUDGET_MS = 6,       -- HARD wall budget per scan quantum; checked every chunk (no lag)
    SCAN_CHUNK = 65536,       -- bytes read per RPM while page-scanning (one syscall per 64 KB)
    SCAN_OVERLAP = 64,        -- re-read tail so a name/header on a chunk boundary is not missed
    USMAP_VERSION = 4,        -- EUsmapVersion.ExplicitEnumValues (CUE4Parse Latest = 5)
    NAME_MAX = 1024,          -- sanity cap on a decoded FName length
    OBJ_MAX = 4000000,        -- sanity cap on GUObjectArray NumElements
    CHUNK_ELEMS = 65536,      -- FChunkedFixedUObjectArray elements per chunk
    MAX_CHUNKS = 65536,       -- sanity cap on chunk-table length while reconstructing it
    PROP_DEPTH = 8,           -- max recursion for nested property types
    MAX_NAME_HITS = 64,       -- cap on candidate FNameEntry anchors before the pool search
    BLOCKBITS = 16,           -- FNameEntryId: comp >> 16 = block, comp & 0xFFFF = offset
    PTR_MIN = 0x10000,        -- plausible user-space heap/image pointer range (prefilter)
    PTR_MAX = 0x7FFFFFFFFFFF,
    COMP_MAX = 0x200000,      -- FName index sanity cap for Obj_Name calibration (core names are small)
    -- Calibrated during the GNames search; these are the candidate sets tried on the anchors.
    NAME_BLOCKS_VARIANTS = { 0x10, 0x08, 0x00, 0x18, 0x20, 0x30 },
    STRIDE_VARIANTS = { 2, 4 },
    HDR_SHIFTS = { 6, 4, 0 },
}

-- EPropertyType byte values (CUE4Parse MappingsProvider/Usmap/EPropertyType.cs). The
-- engine's FFieldClass name for a property maps straight onto these names.
K.PTYPE = {
    ByteProperty = 0, BoolProperty = 1, IntProperty = 2, FloatProperty = 3,
    ObjectProperty = 4, NameProperty = 5, DelegateProperty = 6, DoubleProperty = 7,
    ArrayProperty = 8, StructProperty = 9, StrProperty = 10, TextProperty = 11,
    InterfaceProperty = 12, MulticastDelegateProperty = 13, WeakObjectProperty = 14,
    LazyObjectProperty = 15, AssetObjectProperty = 16, SoftObjectProperty = 17,
    UInt64Property = 18, UInt32Property = 19, UInt16Property = 20, Int64Property = 21,
    Int16Property = 22, Int8Property = 23, MapProperty = 24, SetProperty = 25,
    EnumProperty = 26, FieldPathProperty = 27, OptionalProperty = 28,
    MulticastInlineDelegateProperty = 32, ClassProperty = 31, SoftClassProperty = 33,
}

-- UE5.7 x64 shipping offsets (best-effort; override via UsmapOffsets in absoluteru_dev.lua).
K.OFF = {
    Obj_Class = 0x10, Obj_Name = 0x18, Obj_Outer = 0x20, Obj_InternalIndex = 0x0C,
    Field_Next = 0x28,                      -- UField.Next
    Struct_Super = 0x40, Struct_Children = 0x48, Struct_ChildProps = 0x50,
    FField_Class = 0x08, FField_Next = 0x20, FField_Name = 0x28,
    FFieldClass_Name = 0x00,
    FProp_ArrayDim = 0x38,
    FProp_Size = 0x78,                      -- sizeof(FProperty): subclass fields start here
    Struct_Prop = 0x78,                     -- FStructProperty.Struct
    Array_Inner = 0x78,                     -- FArrayProperty.Inner
    Set_Elem = 0x78,                        -- FSetProperty.ElementProp
    Map_Key = 0x78, Map_Value = 0x80,       -- FMapProperty.KeyProp / ValueProp
    Enum_Under = 0x78, Enum_Enum = 0x80,    -- FEnumProperty.UnderlyingProp / Enum
    Byte_Enum = 0x78,                       -- FByteProperty.Enum
    UEnum_Names = 0x40,                     -- UEnum.Names (TArray<TPair<FName,int64>>)
    UEnum_Elem = 16,                        -- stride of one (FName,int64) pair
    Name_Blocks = 0x10,                     -- FNamePool: offset of the uint8* Blocks[] array
    Name_BlockBits = 16,                    -- FNameEntryId: low bits = offset, high bits = block
    Name_Stride = 2,                        -- FNAME_ALIGNMENT
    Name_HdrShift = 6,                      -- FNameEntryHeader: Len = Header >> 6
}

-- Windows memory constants (same as AbsruKeyProbe/AbsruKeyRead).
K.MEM_COMMIT = 0x1000
K.MEM_PRIVATE = 0x20000
K.MEM_MAPPED = 0x40000
K.MEM_IMAGE = 0x1000000
K.PAGE_GUARD = 0x100
K.READABLE_BITS = 0xEE
K.WRITABLE_BITS = 0xCC

-- Files ------------------------------------------------------------------------

local function writeFile(name, content)
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        return false
    end
    local ok, result = pcall(S.save, content, S.dir .. name)
    return ok and result ~= false
end

local function writeError(where, err)
    S.disabled = true
    S.done = true
    pcall(writeFile, "usmap_error.txt",
        "[AbsruUsmapDump] error at " .. tostring(where) .. ": " .. tostring(err) .. "\n"
        .. "phase=" .. tostring(S.phase) .. " objScanned=" .. tostring(S.objScanned) .. "\n")
end

local function stampNow()
    return tostring(stamp("%Y-%m-%d %H:%M:%S") or nowMs())
end

-- Byte writers (little-endian) -------------------------------------------------

local sbyte, schar, floor = string.byte, string.char, math.floor

local function u8(n)
    return schar(n % 256)
end

local function u16(n)
    n = n % 65536
    return schar(n % 256, floor(n / 256) % 256)
end

local function u32(n)
    -- n may be a non-negative Lua number up to 2^32-1 (0xFFFFFFFF sentinel included).
    return schar(n % 256, floor(n / 256) % 256, floor(n / 65536) % 256, floor(n / 16777216) % 256)
end

local function u64(n)
    -- enum values: write low 32 bits then high 32 bits. Negative values wrap as two's
    -- complement across 64 bits (small magnitudes only, which is all enum values are).
    local lo, hi
    if n < 0 then
        local m = -n
        lo = (4294967296 - (m % 4294967296)) % 4294967296
        hi = (4294967295 - floor(m / 4294967296)) % 4294967296
        if lo == 0 then hi = (hi + 1) % 4294967296 end
    else
        lo = n % 4294967296
        hi = floor(n / 4294967296) % 4294967296
    end
    return u32(lo) .. u32(hi)
end

-- usmap serialiser -------------------------------------------------------------
-- Independent of ffi/engine; _SmokeSerialize exercises it offline. Input:
--   names handled internally (dedup pool); enums = { {name, entries={ {value,name}, ... }}, ... };
--   structs = { {name, super=string|nil, props={ {name, arrayDim, type}, ... }}, ... };
--   type = { t="IntProperty" } | { t="StructProperty", struct=name } |
--           { t="ArrayProperty"/"SetProperty"/"OptionalProperty", inner=type } |
--           { t="EnumProperty", inner=type, enum=name } |
--           { t="MapProperty", inner=keyType, value=valueType }.
local function newPool()
    return { list = {}, index = {} }
end

local function nameIdx(pool, s)
    if s == nil then
        return 0xFFFFFFFF
    end
    s = tostring(s)
    local existing = pool.index[s]
    if existing ~= nil then
        return existing
    end
    local idx = #pool.list
    pool.list[idx + 1] = s
    pool.index[s] = idx
    return idx
end

local function typeBytes(pool, t, depth)
    if type(t) ~= "table" or depth > K.PROP_DEPTH then
        return u8(0xFF)  -- Unknown
    end
    local code = K.PTYPE[t.t]
    if code == nil then
        return u8(0xFF)
    end
    local out = { u8(code) }
    if t.t == "EnumProperty" then
        out[#out + 1] = typeBytes(pool, t.inner, depth + 1)
        out[#out + 1] = u32(nameIdx(pool, t.enum))
    elseif t.t == "StructProperty" then
        out[#out + 1] = u32(nameIdx(pool, t.struct))
    elseif t.t == "ArrayProperty" or t.t == "SetProperty" or t.t == "OptionalProperty" then
        out[#out + 1] = typeBytes(pool, t.inner, depth + 1)
    elseif t.t == "MapProperty" then
        out[#out + 1] = typeBytes(pool, t.inner, depth + 1)
        out[#out + 1] = typeBytes(pool, t.value, depth + 1)
    end
    return table.concat(out)
end

-- Builds the whole file as a byte string. Names are collected while encoding the enum and
-- struct bodies, then the name table is prepended (indices are first-encounter order).
local function serialize(enums, structs)
    local pool = newPool()

    local enumParts = { u32(#enums) }
    for _, e in ipairs(enums) do
        enumParts[#enumParts + 1] = u32(nameIdx(pool, e.name))
        local entries = e.entries or {}
        enumParts[#enumParts + 1] = u16(#entries)       -- LargeEnums: ushort count
        for _, entry in ipairs(entries) do
            enumParts[#enumParts + 1] = u64(entry.value or 0)   -- ExplicitEnumValues: ulong value
            enumParts[#enumParts + 1] = u32(nameIdx(pool, entry.name))
        end
    end

    local structParts = { u32(#structs) }
    for _, st in ipairs(structs) do
        structParts[#structParts + 1] = u32(nameIdx(pool, st.name))
        structParts[#structParts + 1] = u32(nameIdx(pool, st.super))  -- 0xFFFFFFFF when nil
        local props = st.props or {}
        local total = 0
        for _, p in ipairs(props) do
            total = total + (p.arrayDim or 1)
        end
        structParts[#structParts + 1] = u16(total)        -- propertyCount (all slots)
        structParts[#structParts + 1] = u16(#props)        -- serializablePropertyCount
        local schemaIdx = 0
        for _, p in ipairs(props) do
            local dim = p.arrayDim or 1
            structParts[#structParts + 1] = u16(schemaIdx)
            structParts[#structParts + 1] = u8(dim)
            structParts[#structParts + 1] = u32(nameIdx(pool, p.name))
            structParts[#structParts + 1] = typeBytes(pool, p.type, 0)
            schemaIdx = schemaIdx + dim
        end
    end

    local nameParts = { u32(#pool.list) }
    for _, s in ipairs(pool.list) do
        nameParts[#nameParts + 1] = u16(#s)               -- LongFName: ushort length
        nameParts[#nameParts + 1] = s
    end

    local payload = table.concat(nameParts) .. table.concat(enumParts) .. table.concat(structParts)
    local size = #payload
    -- magic, version, then bHasVersioning -- CUE4Parse reads this as an INT32 (4 bytes), not a byte,
    -- for every version >= PackageVersioning. Writing it as one byte shifts the whole stream by 3.
    local header = u16(0x30C4) .. u8(K.USMAP_VERSION) .. u32(0)
        .. u8(0)                                                -- EUsmapCompressionMethod.None
        .. u32(size) .. u32(size)                               -- compSize == decompSize
    return header .. payload, #pool.list
end

-- offline smoke entry: returns the usmap byte string and the name count.
function M._SmokeSerialize(enums, structs)
    return serialize(enums or {}, structs or {})
end

local function toHex(bytes)
    local parts = {}
    local n = #bytes
    for i = 1, n do
        parts[i] = string.format("%02x", sbyte(bytes, i))
    end
    return table.concat(parts)
end

-- FFI reflection ---------------------------------------------------------------

-- Pull the raw C++ address out of an slua UObject. Builds of slua-unreal differ in how
-- the pointer is exposed: some print "<Name>: 0x...." from __tostring, others print only
-- the object path (no address) and offer an accessor instead. Try tostring parsing first,
-- then any address-like method, and REPORT which path worked (addr, via, rawText) so a
-- build where none work can be calibrated from usmap_probe.txt (the TASK-055->056 loop).
local ADDR_METHODS = {
    "GetAddress", "GetAddr", "GetCppPtr", "GetCPPAddress", "GetObjectAddress",
    "GetPtr", "ToPtr", "GetHandle", "GetCPtr", "Address",
}

local function castHex(hex)
    if hex == nil then
        return nil
    end
    local ok, value = pcall(function()
        return S.ffi.cast("uintptr_t", S.ffi.cast("void*", tonumber("0x" .. hex)))
    end)
    if ok and value ~= nil and tonumber(value) ~= 0 then
        return value
    end
    return nil
end

-- Extract a pointer from slua text. This build's __tostring prints "<Type>: <16 hex>" with NO 0x
-- prefix (e.g. "UClass: 00000000275D13D8"). STEP1b hardening: take EXACTLY the 16 hex characters
-- immediately after the ": " separator -- never hex scanned from elsewhere in the string (a loose
-- scan intermittently grabbed a shorter run or a value embedded in a string buffer). The explicit-0x
-- form is kept as a fallback for other builds. The decode-gate in resolveValidated is the real
-- safety net; this just stops the parse itself from returning a bogus address.
local function parseHex(text)
    if type(text) ~= "string" then
        return nil
    end
    -- "<Type>: <16 hex>" -- exactly 16 hex right after ": ".
    local hex = text:match(":%s(%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)")
    if hex ~= nil then
        local v = castHex(hex)
        if v ~= nil then
            return v
        end
    end
    -- explicit 0x form (other builds)
    local hx = text:match("0[xX](%x+)")
    if hx ~= nil and #hx >= 8 and #hx <= 16 then
        return castHex(hx)
    end
    return nil
end

-- Returns addr(uintptr_t|nil), via(string), rawText(string|nil). rawText is the tostring
-- result (trimmed by the caller) so the probe can show the build's actual format.
local function rawAddr(obj)
    local okTs, text = pcall(tostring, obj)
    text = (okTs and type(text) == "string") and text or nil
    local addr = parseHex(text)
    if addr ~= nil then
        return addr, "tostring", text
    end
    for _, name in ipairs(ADDR_METHODS) do
        local method = get(obj, name)
        if type(method) == "function" then
            local okc, res = pcall(method, obj)
            if okc and res ~= nil then
                if type(res) == "number" then
                    local okv, v = pcall(function() return S.ffi.cast("uintptr_t", res) end)
                    if okv and v ~= nil and tonumber(v) ~= 0 then
                        return v, name, text
                    end
                else
                    local p = parseHex(tostring(res))
                    if p ~= nil then
                        return p, name, text
                    end
                end
            end
        end
    end
    return nil, "none", text
end

-- Safe read of `len` bytes at absolute address `addr` into S.buf. Returns true on success;
-- an unmapped/reprotected page makes RPM return FALSE (no fault), and we report false.
local function readMem(addr, len)
    if len > S.bufCap then
        len = S.bufCap
    end
    local ok = S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.buf), len, S.readN)
    return ok ~= 0 and tonumber(S.readN[0]) == len
end

local function readPtr(addr)
    if not readMem(addr, 8) then
        return nil
    end
    return S.ffi.cast("uintptr_t*", S.buf)[0]
end

local function readU32(addr)
    if not readMem(addr, 4) then
        return nil
    end
    return tonumber(S.ffi.cast("uint32_t*", S.buf)[0])
end

local function readU16(addr)
    if not readMem(addr, 2) then
        return nil
    end
    return tonumber(S.ffi.cast("uint16_t*", S.buf)[0])
end

local function readI64(addr)
    if not readMem(addr, 8) then
        return nil
    end
    return tonumber(S.ffi.cast("int64_t*", S.buf)[0])
end

-- Decode an FName at address `fnameAddr` (reads ComparisonIndex) to a Lua string via the
-- calibrated FNamePool (S.gnames, S.off.Name_*). Returns nil when anything is unreadable.
local function decodeName(fnameAddr)
    local comp = readU32(fnameAddr)
    if comp == nil or S.gnames == nil then
        return nil
    end
    local off = S.off
    local block = floor(comp / (2 ^ off.Name_BlockBits))
    local within = comp % (2 ^ off.Name_BlockBits)
    local blockPtr = readPtr(S.gnames + off.Name_Blocks + block * 8)
    if blockPtr == nil then
        return nil
    end
    local entryAddr = blockPtr + within * off.Name_Stride
    local header = readU16(entryAddr)
    if header == nil then
        return nil
    end
    local isWide = header % 2
    local len = floor(header / (2 ^ off.Name_HdrShift))
    if isWide == 1 or len <= 0 or len > K.NAME_MAX then
        return nil
    end
    if not readMem(entryAddr + 2, len) then
        return nil
    end
    local bytes = S.ffi.string(S.buf, len)
    return bytes
end

-- Struct-free FName decode, used ONLY for calibration diagnostics: reads the entry directly at
-- blockPtr + within*stride, so a name whose block base we already know can be checked without
-- having located the FNamePool struct. Returns (string|nil, reason).
local function decodeAtBlock(blockPtr, within, stride, shift)
    if blockPtr == nil then
        return nil, "block_nil"
    end
    local entryAddr = blockPtr + within * stride
    local header = readU16(entryAddr)
    if header == nil then
        return nil, "hdr_unread"
    end
    if header % 2 == 1 then
        return nil, "wide"
    end
    local len = floor(header / (2 ^ shift))
    if len <= 0 or len > K.NAME_MAX then
        return nil, "len=" .. len
    end
    if not readMem(entryAddr + 2, len) then
        return nil, "str_unread"
    end
    return S.ffi.string(S.buf, len), "ok"
end

-- After the anchor's name entry is found, derive Blocks[anchorBlock] (= entry - within*stride),
-- pick the stride for which the anchor itself decodes to its known name, then try to decode every
-- UClass seed from that same block base. A block-0 seed needs no pool struct, so the probe can show
-- per-anchor comp/block/within/blockPtr/header/decoded and reveal exactly where a 2nd/3rd anchor
-- fails (wrong stride/shift, or simply a higher block that only the located pool struct can reach).
local function calibrateAnchors()
    local hit = S.nameHits and S.nameHits[1]
    if hit == nil or S.anchorComp == nil then
        return
    end
    local bb = K.BLOCKBITS
    local anchorBlock = floor(S.anchorComp / (2 ^ bb))
    local anchorWithin = S.anchorComp % (2 ^ bb)
    local stride, blocks0
    for _, st in ipairs(K.STRIDE_VARIANTS) do
        local b0 = hit.entry - anchorWithin * st
        if decodeAtBlock(b0, anchorWithin, st, hit.shift) == S.anchorName then
            stride, blocks0 = st, b0
            break
        end
    end
    S.anchorStride, S.anchorShift, S.anchorBlock0 = stride, hit.shift, blocks0
    local lines = {}
    for _, seed in ipairs(S.seeds) do
        local comp = readU32(seed.addr + S.off.Obj_Name)
        local rec = "  anchor " .. tostring(seed.name) .. " comp=" .. tostring(comp)
        if comp ~= nil then
            local block = floor(comp / (2 ^ bb))
            local within = comp % (2 ^ bb)
            rec = rec .. " block=" .. block .. " within=" .. within
            if stride ~= nil and blocks0 ~= nil and block == anchorBlock then
                local header = readU16(blocks0 + within * stride)
                local decoded, reason = decodeAtBlock(blocks0, within, stride, hit.shift)
                rec = rec .. " blockPtr=" .. string.format("0x%X", tonumber(blocks0))
                    .. " header=" .. (header ~= nil and string.format("0x%X", header) or "nil")
                    .. " decoded=" .. (decoded ~= nil and decoded or ("nil:" .. tostring(reason)))
            else
                rec = rec .. " (other block -> needs pool struct)"
            end
        end
        lines[#lines + 1] = rec
    end
    S.anchorDecode = lines
end

-- Candidate UObject field offsets to probe on the anchors (0x08..0x48, step 4).
local OFF_CANDS = {
    0x08, 0x0C, 0x10, 0x14, 0x18, 0x1C, 0x20, 0x24, 0x28, 0x2C, 0x30, 0x34, 0x38, 0x3C, 0x40,
    0x44, 0x48,
}

-- Calibrate the UObject layout on the three UClass anchors BEFORE the pool search. A wrong
-- Obj_Name makes comp (FName ComparisonIndex) read a pointer or garbage, which poisons the whole
-- GNames search (TASK-057 fix #4 probe: comp read as 0 / a pointer / 29729-block garbage). For
-- each candidate offset we read uint32 at +off (comp) and +off+4 (FName.Number) and a pointer at
-- +off for Object/Actor/Class, classify the offset, and -- preferring the standard slots -- pick
-- Obj_Name (comp small, nonzero, distinct, Number==0), Obj_Class (a plausible pointer) and
-- Obj_InternalIndex (small, nonzero). The full table goes to usmap_probe.txt to disambiguate.
local function calibrateOffsets()
    if S.offCalibrated then
        return
    end
    S.offCalibrated = true
    local seeds = S.seeds
    if seeds == nil or #seeds < 3 then
        S.offTable = { "offtable: need 3 UClass anchors (have "
            .. tostring(seeds and #seeds or 0) .. "), kept defaults" }
        return
    end
    -- Only Obj_Name is auto-applied: its signature (small + distinct + Number==0 across all three
    -- anchors) is a strong discriminator. Obj_Class / Obj_InternalIndex are only CLASSIFIED in the
    -- table (ptr? / idx?) -- many offsets look plausible there, so auto-picking would be a worse
    -- guess than the defaults; adjust them via UsmapOffsets from the table if the defaults look off.
    local nameOff
    local idxCands = {} -- offsets whose 3 anchors read small, nonzero, distinct, non-pointer: InternalIndex?
    local body = {}
    for _, off in ipairs(OFF_CANDS) do
        local c1 = readU32(seeds[1].addr + off)
        local c2 = readU32(seeds[2].addr + off)
        local c3 = readU32(seeds[3].addr + off)
        local n1 = readU32(seeds[1].addr + off + 4)
        local n2 = readU32(seeds[2].addr + off + 4)
        local n3 = readU32(seeds[3].addr + off + 4)
        local p1 = readPtr(seeds[1].addr + off)
        local p2 = readPtr(seeds[2].addr + off)
        local p3 = readPtr(seeds[3].addr + off)
        local nonZero = c1 ~= nil and c2 ~= nil and c3 ~= nil and c1 > 0 and c2 > 0 and c3 > 0
        local small = nonZero and c1 < K.COMP_MAX and c2 < K.COMP_MAX and c3 < K.COMP_MAX
        local distinct = c1 ~= c2 and c2 ~= c3 and c1 ~= c3
        local numZero = n1 == 0 and n2 == 0 and n3 == 0
        local function okPtr(p)
            return p ~= nil and tonumber(p) >= K.PTR_MIN and tonumber(p) <= K.PTR_MAX
        end
        local isPtr = okPtr(p1) and okPtr(p2) and okPtr(p3)
        -- InternalIndex: small, nonzero, DISTINCT across the three anchors, and not a pointer.
        -- Distinctness is the key discriminator (object indices differ; shared values like 1/1/24
        -- are rejected). Obj_Name is excluded afterwards so its slot is not mistaken for the index.
        local idxLike = nonZero and distinct and not isPtr
            and c1 < K.OBJ_MAX and c2 < K.OBJ_MAX and c3 < K.OBJ_MAX
        local tags = {}
        if small and distinct and numZero then tags[#tags + 1] = "NAME?" end
        if idxLike then tags[#tags + 1] = "IDX?" end
        if isPtr then tags[#tags + 1] = "ptr?" end
        body[#body + 1] = string.format("  off=0x%02X O=%s A=%s C=%s num0=%s ptr=%s %s", off,
            tostring(c1), tostring(c2), tostring(c3), tostring(numZero), tostring(isPtr),
            #tags > 0 and table.concat(tags, ",") or "-")
        if small and distinct and numZero and (nameOff == nil or off == 0x18) then
            nameOff = off
        end
        if idxLike then idxCands[#idxCands + 1] = off end
    end
    -- A pinned Obj_Name (UsmapOffsets in absoluteru_dev.lua) wins: keep the user's choice, still
    -- print the table so it can be re-checked. Otherwise apply the auto-detected NAME? offset.
    local pinned = S.offOverride ~= nil and type(S.offOverride.Obj_Name) == "number"
    if nameOff ~= nil and not pinned then S.off.Obj_Name = nameOff end
    -- Obj_InternalIndex: auto-apply the first IDX? offset that is not the Obj_Name slot. A pinned
    -- UsmapOffsets.Obj_InternalIndex wins (so the operator can set it from the table without a build).
    local idxOff
    for _, off in ipairs(idxCands) do
        if off ~= S.off.Obj_Name then idxOff = off; break end
    end
    local pinnedIdx = S.offOverride ~= nil and type(S.offOverride.Obj_InternalIndex) == "number"
    if pinnedIdx then
        S.off.Obj_InternalIndex = S.offOverride.Obj_InternalIndex
    elseif idxOff ~= nil then
        S.off.Obj_InternalIndex = idxOff
    end
    table.insert(body, 1, "offtable Obj_Name=" .. string.format("0x%X", S.off.Obj_Name)
        .. (pinned and " (pinned via UsmapOffsets)"
            or (nameOff == nil and " (NOT calibrated -> default; inspect NAME? rows)" or " (auto-calibrated)"))
        .. " | Obj_InternalIndex=" .. string.format("0x%X", S.off.Obj_InternalIndex)
        .. (pinnedIdx and " (pinned via UsmapOffsets)"
            or (idxOff ~= nil and " (auto-calibrated)" or " (NOT calibrated -> default; inspect IDX? rows)"))
        .. " | Obj_Class=" .. string.format("0x%X", S.off.Obj_Class)
        .. " (confirm vs ptr?/IDX? rows)")
    S.offTable = body
end

local function objName(objAddr)
    return decodeName(objAddr + S.off.Obj_Name)
end

local function objClassName(objAddr)
    local classPtr = readPtr(objAddr + S.off.Obj_Class)
    if classPtr == nil then
        return nil, nil
    end
    return decodeName(classPtr + S.off.Obj_Name), classPtr
end

-- Calibration ------------------------------------------------------------------
-- Seed objects whose names we know from slua; used to (a) locate GNames and (b) confirm
-- the UObject/FName offsets by matching a decoded name to slua's GetName().
local SEEDS = { "Object", "Actor", "Class", "Vector", "Rotator", "Transform", "LinearColor" }

-- One-line, single-line-safe clip for raw slua text in the probe.
local function clip120(text)
    if text == nil then
        return "nil"
    end
    text = tostring(text):gsub("[\r\n\t]", " ")
    if #text > 120 then
        return text:sub(1, 120) .. "..."
    end
    return text
end

-- Resolves the seed classes, records per-seed diagnostics (written to usmap_probe.txt even
-- when nothing resolves), and -- for the first class -- captures its slua metatable keys and
-- a default-object (CDO) address attempt, so a build where tostring carries no pointer can be
-- calibrated: the probe then shows the real tostring format and any address-like accessor.
local function gatherSeeds()
    local seeds = {}
    local diag = {}
    for _, name in ipairs(SEEDS) do
        local cls = importSafe(name)
        local rec = { name = name, imported = type(cls) }
        if cls ~= nil then
            local addr, via, text = rawAddr(cls)
            local known = objectName(cls)
            rec.raw = clip120(text)
            rec.via = via
            rec.addr = addr ~= nil and string.format("0x%X", tonumber(addr) or 0) or "nil"
            rec.gname = type(known) == "string" and known or "nil"
            if addr ~= nil and type(known) == "string" and known ~= "" then
                seeds[#seeds + 1] = { addr = addr, name = known, comp = nil }
            end
            if S.anchorMeta == nil then
                local okm, keys = pcall(U.metaKeys, cls)
                if okm and type(keys) == "table" then
                    S.anchorMeta = keys
                end
                -- A UClass may print no address while its CDO (a real UObject) does.
                local okc, cdo = U.callMethod(cls, "GetDefaultObject")
                if okc and cdo ~= nil then
                    local caddr, cvia, ctext = rawAddr(cdo)
                    rec.cdo = "via=" .. tostring(cvia) .. " addr="
                        .. (caddr ~= nil and string.format("0x%X", tonumber(caddr) or 0) or "nil")
                        .. " raw=" .. clip120(ctext)
                end
            end
        end
        diag[#diag + 1] = rec
    end
    S.seedDiag = diag
    return seeds
end

-- Reads up to `want` bytes at `addr` into the dedicated scan buffer S.scanBuf. RPM copies
-- up to the first unmapped page and returns a partial count, so a hole yields a prefix, not
-- a fault. Returns the byte count actually read (0 on an unreadable first page).
local function readChunk(addr, want)
    if want > S.scanCap then
        want = S.scanCap
    end
    S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.scanBuf), want, S.readN)
    return tonumber(S.readN[0]) or 0
end

-- Like readChunk but into the SEPARATE block buffer S.blkBuf, so an inner block scan can run while
-- an outer scanSlots pass still holds valid words in S.scanBuf.
local function readBlock(addr, want)
    if want > S.scanCap then
        want = S.scanCap
    end
    S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.blkBuf), want, S.readN)
    return tonumber(S.readN[0]) or 0
end

-- Scan a bounded heap block [base, base+maxBytes) for the first 8-byte word equal to `target`,
-- returning its byte offset, or nil. Reads in SCAN_CHUNK pieces into S.blkBuf; a hole ends the scan.
local function findAddrInBlock(base, maxBytes, target)
    local pos = 0
    while pos < maxBytes do
        local want = K.SCAN_CHUNK
        if pos + want > maxBytes then want = maxBytes - pos end
        local got = readBlock(base + pos, want)
        if got < 8 then return nil end
        local slots = floor(got / 8)
        local arr = S.ffi.cast("uint64_t*", S.blkBuf)
        for i = 0, slots - 1 do
            if tonumber(arr[i]) == target then return pos + i * 8 end
        end
        if got < want then return nil end
        pos = pos + got
    end
    return nil
end

-- When the user pinned a layout value via UsmapOffsets (absoluteru_dev.lua), the calibration tries
-- only that value; otherwise it sweeps the default candidate list. Lets the peer fix Name_Stride /
-- Name_HdrShift / Name_BlockBits from the offset table without a code change.
local function variantsFor(overrideKey, defaults)
    if S.offOverride ~= nil and type(S.offOverride[overrideKey]) == "number" then
        return { S.offOverride[overrideKey] }
    end
    return defaults
end

-- Step 1 of GNames: page-scan the heap (private RW) for the anchor seed's name string,
-- preceded by a valid FNameEntry length header. A hit gives the entry's address AND
-- calibrates the header shift (how Len is packed), with no guess about where GNames is.
local function scanNames()
    local anchor = S.seeds[1]
    if S.anchorComp == nil then
        S.anchorComp = readU32(anchor.addr + S.off.Obj_Name)
        S.anchorName = anchor.name
    end
    local needle = S.anchorName
    if S.anchorComp == nil or type(needle) ~= "string" or #needle < 3 then
        return "none"
    end
    local need = #needle
    local regions = S.privRegions
    local deadline = nowMs() + S.scanBudgetMs
    local ri, pos = S.nRi, S.nPos
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos < size do
            local chunkAddr = base + pos
            local want = K.SCAN_CHUNK
            if pos + want > size then want = size - pos end
            local got = readChunk(chunkAddr, want)
            if got >= need + 2 then
                local s = S.ffi.string(S.scanBuf, got)
                local from = 1
                while true do
                    local p = s:find(needle, from, true)
                    if p == nil then
                        break
                    end
                    if p >= 3 then
                        local h = s:byte(p - 2) + s:byte(p - 1) * 256
                        if (h % 2) == 0 then
                            for _, shift in ipairs(variantsFor("Name_HdrShift", K.HDR_SHIFTS)) do
                                if floor(h / (2 ^ shift)) == need then
                                    local entryBase = chunkAddr + (p - 1) - 2
                                    local key = tonumber(entryBase)
                                    if not S.seenHit[key] then
                                        S.seenHit[key] = true
                                        S.nameHits[#S.nameHits + 1] = { entry = entryBase, shift = shift }
                                    end
                                    break
                                end
                            end
                        end
                    end
                    from = p + 1
                    if #S.nameHits >= K.MAX_NAME_HITS then
                        break
                    end
                end
            end
            if got < want then
                pos = pos + (got > 0 and got or 0) + K.PAGE
            elseif pos + got >= size then
                pos = size
            else
                pos = pos + got - K.SCAN_OVERLAP
            end
            if #S.nameHits >= K.MAX_NAME_HITS then
                S.nRi, S.nPos = ri, pos
                return "ready"
            end
            if nowMs() >= deadline then
                S.nRi, S.nPos = ri, pos
                return "more"
            end
        end
        ri = ri + 1
        pos = 0
    end
    S.nRi, S.nPos = ri, pos
    return #S.nameHits > 0 and "ready" or "none"
end

-- Known core FNames expected near the start of the first pool block.
local KNOWN_NAMES = {
    None = true, Object = true, Actor = true, Class = true, ByteProperty = true,
    IntProperty = true, BoolProperty = true, FloatProperty = true, NameProperty = true,
    StructProperty = true, ObjectProperty = true, Function = true, Package = true,
}

-- Sequentially walk an FName block from bp, decoding consecutive FNameEntry records with the
-- calibrated stride/shift: header=readU16(p); len=header>>shift; wide=header&1; name follows the
-- 2-byte header; advance by 2 + (wide? len*2 : len), aligned up to stride. Returns the collected
-- names, the count of plausible ASCII names (len 1..64) and how many are known core names.
local function walkBlock(bp, maxN, stride, shift)
    local names, valid, known = {}, 0, 0
    local p = bp
    for _ = 1, maxN do
        local header = readU16(p)
        if header == nil then break end
        local wide = header % 2
        local len = floor(header / (2 ^ shift))
        if len <= 0 or len > K.NAME_MAX then break end
        local nm
        if wide == 0 then
            if not readMem(p + 2, len) then break end
            nm = S.ffi.string(S.buf, len)
            if len >= 1 and len <= 128 then valid = valid + 1 end
            if KNOWN_NAMES[nm] then known = known + 1 end
        else
            nm = "<wide len=" .. len .. ">"
        end
        names[#names + 1] = nm
        local step = 2 + (wide == 1 and len * 2 or len)
        step = step + ((stride - step % stride) % stride) -- align up to stride
        p = p + step
    end
    return names, valid, known
end

-- Dump 512 raw bytes (hex+ASCII) from bp and the names walked forward from it, for offline review.
-- Written unconditionally for the first candidate (and for a confirmed base), so the real
-- FNameEntry layout is visible even when nothing is confirmed. Returns names, valid, known.
local function dumpPool(bp, stride, shift)
    local names, valid, known = walkBlock(bp, 64, stride, shift)
    S.lastDump = { bp = tonumber(bp), valid = valid, known = known, n = #names, names = names }
    local got = readChunk(bp, 512)
    local hs = S.ffi.string(S.scanBuf, got)
    local dl = { "block dump bp=" .. string.format("0x%X", tonumber(bp)) .. " got=" .. tostring(got)
        .. " valid=" .. valid .. " known=" .. known }
    for o = 0, got - 1, 16 do
        local hexp, asc = {}, {}
        for j = 0, 15 do
            if o + j < got then
                local b = hs:byte(o + j + 1)
                hexp[#hexp + 1] = string.format("%02X", b)
                asc[#asc + 1] = (b >= 32 and b < 127) and string.char(b) or "."
            end
        end
        dl[#dl + 1] = string.format("  +%03X  %-47s  %s", o, table.concat(hexp, " "), table.concat(asc))
    end
    dl[#dl + 1] = ""
    pcall(writeFile, "usmap_block.txt", table.concat(dl, "\n"))
    pcall(writeFile, "usmap_names.txt",
        #names .. " names walked from bp=" .. string.format("0x%X", tonumber(bp))
        .. " (valid=" .. valid .. " known=" .. known .. ")\n  " .. table.concat(names, "\n  ") .. "\n")
    return names, valid, known
end

-- Step 2 of GNames: locate the FNamePool WITHOUT the anchor comparison index (unstable across runs,
-- so it cannot index entries). A name hit is a real FNameEntry inside a pool block; the Blocks[block]
-- pointer that addresses that block is stored inline in the exe image and holds the block BASE, which
-- sits at or just below the hit (by within*stride <= BLOCK_SPAN). So:
--   (1) always dump by walking forward from the first hit entry (a valid record) -- the guaranteed
--       artifact, so usmap_block.txt / usmap_names.txt exist even if nothing is confirmed;
--   (2) scan image (+private on request) for any 8-byte pointer value V in [hit - BLOCK_SPAN, hit],
--       walk its block, and confirm the pool on >=20 plausible names or any core name; then pin
--       Blocks[block]=V and gnames and stop. No comp, no target set.
local BLOCK_SPAN = 0x20000 -- max byte offset of an entry within one FName block (0xFFFF * stride 2)

local function scanPool()
    local hit = S.nameHits and S.nameHits[1]
    if hit == nil then
        return "none"
    end
    local bb = (S.offOverride and tonumber(S.offOverride.Name_BlockBits)) or K.BLOCKBITS
    local nb = variantsFor("Name_Blocks", K.NAME_BLOCKS_VARIANTS)[1]
    local stride = variantsFor("Name_Stride", K.STRIDE_VARIANTS)[1]
    local shift = hit.shift
    if S.poolInit == nil then
        S.poolInit = true
        S.off.Name_Blocks, S.off.Name_Stride, S.off.Name_HdrShift, S.off.Name_BlockBits =
            nb, stride, shift, bb
        -- (1) guaranteed dump: walk forward from the hit entry itself (always a valid record start)
        local ok, e = pcall(dumpPool, hit.entry, stride, shift)
        if not ok then S.dumpErr = tostring(e) end
        local combined = {}
        for _, e in ipairs(S.imgRegions) do combined[#combined + 1] = e end
        if S.scanPrivatePool then
            for _, e in ipairs(S.privRegions) do combined[#combined + 1] = e end
        end
        S.poolRegions = combined
        S.pRi, S.pPos = 1, 0
    end
    -- (2) find the Blocks[] pointer: a value V in [hit - BLOCK_SPAN, hit] whose block walks clean.
    local lo = tonumber(hit.entry) - BLOCK_SPAN
    local hiv = tonumber(hit.entry)
    local regions = S.poolRegions
    local deadline = nowMs() + S.scanBudgetMs
    local ri, pos = S.pRi, S.pPos
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos < size do
            local chunkAddr = base + pos
            local want = K.SCAN_CHUNK
            if pos + want > size then want = size - pos end
            local got = readChunk(chunkAddr, want)
            local slots = floor(got / 8)
            if slots > 0 then
                local arr = S.ffi.cast("uint64_t*", S.scanBuf)
                for i = 0, slots - 1 do
                    local v = tonumber(arr[i])
                    if v >= lo and v <= hiv then
                        local names, valid, known = walkBlock(v, 40, stride, shift)
                        if valid >= 20 or known >= 1 then
                            local A = chunkAddr + i * 8
                            S.gnames = A - nb -- block 0 guess (comp unknown); Blocks[0] holds the base
                            pcall(dumpPool, v, stride, shift)
                            S.gLayout = { Name_Blocks = nb, Name_Stride = stride, Name_HdrShift = shift,
                                Name_BlockBits = bb, gnames = string.format("0x%X", tonumber(S.gnames)),
                                blockBase = string.format("0x%X", v),
                                blocksSlot = string.format("0x%X", tonumber(A)),
                                validated = "walk valid=" .. valid .. " known=" .. known,
                                via_entry = string.format("0x%X", tonumber(hit.entry)) }
                            S.pRi, S.pPos = ri, pos
                            return "found"
                        end
                    end
                end
            end
            if got < want then
                pos = pos + (got > 0 and got or 0) + K.PAGE
            elseif pos + got >= size then
                pos = size
            else
                pos = pos + got - 8
            end
            if nowMs() >= deadline then
                S.pRi, S.pPos = ri, pos
                return "more"
            end
        end
        ri = ri + 1
        pos = 0
    end
    S.pRi, S.pPos = ri, pos
    return "none"
end

-- Drives the two GNames sub-steps (names -> pool). Returns "found"/"more"/"none".
local function scanGNames()
    if #S.seeds < 2 then
        return "none"
    end
    if S.gstep == nil then
        pcall(calibrateOffsets) -- fix the UObject offsets on the anchors before anything reads comp
        S.gstep = "names"
        S.nRi, S.nPos = 1, 0
    end
    if S.gstep == "names" then
        local r = scanNames()
        if r == "more" then
            return "more"
        end
        if r == "none" then
            return "none"
        end
        S.gstep = "pool"
        S.poolInit = nil
        pcall(calibrateAnchors) -- fills S.anchorDecode / S.anchorBlock0 for the probe (diagnostic only)
        return "more"
    end
    return scanPool()
end

-- fix #14: name-decode validation found nothing across all 1041 image regions (wrong stride, wrong
-- indirection, or a non-chunked layout). Stop guessing: we hold the EXACT address of a live anchor
-- UObject (gatherSeeds -> its +0x18 decodes "Object"), so locate GUObjectArray by the exact appearance
-- of that address as an item.Object field, deriving the stride from the find. An FUObjectItem is
-- { UObject* Object; int32 Flags, ClusterRootIndex, SerialNumber } (itemSize 0x18 or 0x10).

-- An item looks live when its Object field (+0) is a heap UObject whose Obj_Class slot is itself a heap
-- pointer. Returns that Object pointer (number) or nil. Name-independent -- used only to gate the
-- expensive exact-address block scan and to verify stride neighbours, never as the match criterion.
local function liveItemObj(itemBase)
    local o = readPtr(itemBase)
    if o == nil then return nil end
    local on = tonumber(o)
    if on < K.PTR_MIN or on > K.PTR_MAX or on % 4 ~= 0 then return nil end
    local cls = readPtr(on + S.off.Obj_Class)
    if cls == nil then return nil end
    local cn = tonumber(cls)
    if cn < K.PTR_MIN or cn > K.PTR_MAX then return nil end
    return on
end

-- Budgeted, resumable scan of `regions` for an 8-byte slot where pred(value, slotAddr) is truthy.
-- Returns that truthy value (caller inspects it), "more" when the frame budget is hit (resume with the
-- saved S.oRi/S.oPos/S.oSlot cursor), or "done" when the regions are exhausted. The deadline is checked
-- EVERY 512 preds, not just per 64 KB chunk, so a heavy pred cannot overrun the frame budget (= lag).
-- S.oScanned accumulates the candidates examined this pass. pred must not return "more"/"done".
local function scanSlots(pred, regions)
    regions = regions or S.scanRegions
    local deadline = nowMs() + S.scanBudgetMs
    local ri, pos, startSlot = S.oRi, S.oPos, S.oSlot or 0
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos < size do
            local chunkAddr = base + pos
            local want = K.SCAN_CHUNK
            if pos + want > size then want = size - pos end
            local got = readChunk(chunkAddr, want)
            local slots = floor(got / 8)
            if slots > 0 then
                local arr = S.ffi.cast("uint64_t*", S.scanBuf)
                local i = startSlot
                while i < slots do
                    local res = pred(tonumber(arr[i]), chunkAddr + i * 8)
                    S.oScanned = (S.oScanned or 0) + 1
                    if res then
                        S.oRi, S.oPos, S.oSlot = ri, pos, 0
                        return res
                    end
                    i = i + 1
                    if (i % 512) == 0 and nowMs() >= deadline then
                        S.oRi, S.oPos, S.oSlot = ri, pos, i
                        return "more"
                    end
                end
            end
            startSlot = 0
            if got < want then
                pos = pos + (got > 0 and got or 0) + K.PAGE
            elseif pos + got >= size then
                pos = size
            else
                pos = pos + got - 8
            end
            if nowMs() >= deadline then
                S.oRi, S.oPos, S.oSlot = ri, pos, 0
                return "more"
            end
        end
        ri = ri + 1
        pos = 0
    end
    S.oRi, S.oPos, S.oSlot = ri, pos, 0
    return "done"
end

-- One-line-per summary of a region list: count, total MB, the covered address range, and the largest
-- few regions -- so a probe miss shows whether the exe's writable .data region was actually enumerated.
local function regionCoverage(regions)
    local n = #regions
    local total, lo, hi = 0, nil, nil
    local sorted = {}
    for _, e in ipairs(regions) do
        local b, s = tonumber(e.base), tonumber(e.size)
        total = total + s
        if lo == nil or b < lo then lo = b end
        if hi == nil or b + s > hi then hi = b + s end
        sorted[#sorted + 1] = { b = b, s = s }
    end
    table.sort(sorted, function(a, c) return a.s > c.s end)
    local top = {}
    for i = 1, math.min(8, #sorted) do
        top[#top + 1] = string.format("    0x%X (%.2f MB)", sorted[i].b, sorted[i].s / 1048576)
    end
    return string.format("regions=%d total=%.2f MB range=0x%X..0x%X\n  largest:\n%s",
        n, total / 1048576, lo or 0, hi or 0, table.concat(top, "\n"))
end

local OA_STRIDES = { 0x18, 0x10 }   -- FUObjectItem size candidates (UE5 default 0x18)

-- The slot at `cell` holds the anchor's address as an FUObjectItem.Object field. Confirm it is a true
-- item boundary and return the stride: both the cell and its neighbours (one stride away) must be live
-- items. A coincidental appearance of the address elsewhere has no such live-item lattice around it.
local function strideAt(cell)
    if liveItemObj(cell) == nil then return nil end
    for _, s in ipairs(OA_STRIDES) do
        if liveItemObj(cell - s) ~= nil and liveItemObj(cell + s) ~= nil then return s end
    end
    for _, s in ipairs(OA_STRIDES) do            -- cell may be chunk[0] (no live prev): accept 2 fwd
        if liveItemObj(cell + s) ~= nil and liveItemObj(cell + 2 * s) ~= nil then return s end
    end
    return nil
end

-- Region-coverage report, tagged by class (IMAGE/PRIVATE/MAPPED), with per-class totals and -- the key
-- diagnostic -- which region each anchor address falls in (so a missing heap region is obvious). Written
-- at the START of the objarray phase, before the scan, so coverage is visible even on a miss.
local function regionsReport()
    local regs = S.scanRegions or {}
    local a1 = S.anchorObjAddr
    local a2 = S.seeds[2] and tonumber(S.seeds[2].addr) or nil
    local cnt, tot = {}, {}
    local a1reg, a2reg = "NOT IN SET", "NOT IN SET"
    local sorted = {}
    for _, e in ipairs(regs) do
        local b, sz, cls = tonumber(e.base), tonumber(e.size), e.cls or "?"
        cnt[cls] = (cnt[cls] or 0) + 1
        tot[cls] = (tot[cls] or 0) + sz
        if a1 ~= nil and a1 >= b and a1 < b + sz then a1reg = string.format("0x%X..0x%X %s", b, b + sz, cls) end
        if a2 ~= nil and a2 >= b and a2 < b + sz then a2reg = string.format("0x%X..0x%X %s", b, b + sz, cls) end
        sorted[#sorted + 1] = { b = b, s = sz, c = cls }
    end
    table.sort(sorted, function(x, y) return x.s > y.s end)
    local top = {}
    for i = 1, math.min(16, #sorted) do
        top[#top + 1] = string.format("    0x%X  %.2f MB  %s", sorted[i].b, sorted[i].s / 1048576, sorted[i].c)
    end
    local function cls(c) return string.format("%s regions=%d total=%.2f MB", c, cnt[c] or 0, (tot[c] or 0) / 1048576) end
    return table.concat({
        "[AbsruUsmapDump] region coverage @ " .. stampNow(),
        "anchor Object addr = " .. (a1 ~= nil and string.format("0x%X", a1) or "nil") .. "  region: " .. a1reg,
        "anchor[2] addr     = " .. (a2 ~= nil and string.format("0x%X", a2) or "nil") .. "  region: " .. a2reg,
        "exe_base = " .. (S.exeBase ~= nil and string.format("0x%X", S.exeBase) or "unknown"),
        "total regions = " .. #regs,
        cls("IMAGE"), cls("PRIVATE"), cls("MAPPED"),
        "largest regions:",
        table.concat(top, "\n"),
        "",
    }, "\n")
end

-- Locate GUObjectArray by scanning ALL committed readable+writable regions (IMAGE + PRIVATE + MAPPED --
-- the array, its FUObjectItem chunks and the UObjects live on the HEAP, not in the exe image) for the
-- EXACT anchor-object address. The predicate is a bare 8-byte compare; only on an exact hit does it
-- verify the slot is a real item boundary (strideAt), so the pass is cheap and non-lagging. On the first
-- confirmed cell it walks the local chunk to a base and a bounded live-item count, for dump/sampling.
-- Resumable via S.oRi/S.oPos/S.oSlot; region coverage is dumped up front.
local function scanObjArray()
    if #S.seeds < 1 then return "none" end
    if S.anchorObjAddr == nil then
        S.anchorObjAddr = tonumber(S.seeds[1].addr)
        if S.anchorObjAddr == nil then return "none" end
    end
    if S.oaStep == nil then
        S.oaStep, S.oRi, S.oPos, S.oSlot, S.oScanned = "scan", 1, 0, 0, 0
        pcall(writeFile, "usmap_regions.txt", regionsReport()) -- peer #1/#5: coverage before the scan
    end
    if S.oaStep == "scan" then
        local target = S.anchorObjAddr
        local hit = scanSlots(function(v, slot)
            if v ~= target then return nil end       -- cheap: bare address compare, no deref
            local stride = strideAt(slot)             -- only on an exact match: confirm a real cell
            if stride == nil then return nil end       -- coincidental address elsewhere -> keep scanning
            return { cell = slot, stride = stride }
        end, S.scanRegions)
        if hit == "more" then return "more" end
        if type(hit) ~= "table" then
            S.oaMiss = true
            return "none"
        end
        local cell, stride = hit.cell, hit.stride
        -- walk backward to the chunk/array base (bounded to one chunk), then count live items forward.
        local base = cell
        for _ = 1, K.CHUNK_ELEMS do
            local prev = base - stride
            if liveItemObj(prev) ~= nil then base = prev else break end
        end
        local num = 0
        for i = 0, K.CHUNK_ELEMS - 1 do
            if liveItemObj(base + i * stride) ~= nil then num = i + 1 else break end
        end
        -- confirm: how many anchor addresses sit in this local chunk (anchor1 always does).
        local confirms, matches = 0, {}
        for _, s in ipairs(S.seeds) do
            local a = tonumber(s.addr)
            if a ~= nil then
                local o = findAddrInBlock(base, num * stride + stride, a)
                if o ~= nil and o % stride == 0 then confirms = confirms + 1; matches[s.name] = o end
            end
        end
        S.objArray = { items = base, objects = base, fixed = true, itemSize = stride, num = num,
            base = cell, cell = cell, confirms = confirms, matches = matches,
            idx0 = floor((cell - base) / stride), chunks = 1 }
        return "found"
    end
    return "none"
end

local function objectAt(index)
    local arr = S.objArray
    if arr.fixed then
        -- FFixedUObjectArray: Objects points straight at item[0]; no chunk indirection.
        return readPtr(arr.items + index * arr.itemSize)
    end
    local chunk = floor(index / K.CHUNK_ELEMS)
    local within = index % K.CHUNK_ELEMS
    local chunkPtr = readPtr(arr.objects + chunk * 8)
    if chunkPtr == nil then
        return nil
    end
    return readPtr(chunkPtr + within * arr.itemSize)
end

-- Property typing --------------------------------------------------------------

-- Reads one FProperty (at propAddr) into a usmap type spec, recursing for containers.
local function propType(propAddr, depth)
    if propAddr == nil or depth > K.PROP_DEPTH then
        return { t = "Unknown" }
    end
    local off = S.off
    local fclass = readPtr(propAddr + off.FField_Class)
    if fclass == nil then
        return { t = "Unknown" }
    end
    local tname = decodeName(fclass + off.FFieldClass_Name)
    if tname == nil or K.PTYPE[tname] == nil then
        return { t = "Unknown" }
    end
    local spec = { t = tname }
    if tname == "StructProperty" then
        local structPtr = readPtr(propAddr + off.Struct_Prop)
        spec.struct = structPtr ~= nil and objName(structPtr) or nil
    elseif tname == "ArrayProperty" then
        spec.inner = propType(readPtr(propAddr + off.Array_Inner), depth + 1)
    elseif tname == "SetProperty" then
        spec.inner = propType(readPtr(propAddr + off.Set_Elem), depth + 1)
    elseif tname == "OptionalProperty" then
        spec.inner = propType(readPtr(propAddr + off.FProp_Size), depth + 1)
    elseif tname == "MapProperty" then
        spec.inner = propType(readPtr(propAddr + off.Map_Key), depth + 1)
        spec.value = propType(readPtr(propAddr + off.Map_Value), depth + 1)
    elseif tname == "EnumProperty" then
        spec.inner = propType(readPtr(propAddr + off.Enum_Under), depth + 1)
        local enumPtr = readPtr(propAddr + off.Enum_Enum)
        spec.enum = enumPtr ~= nil and objName(enumPtr) or nil
    elseif tname == "ByteProperty" then
        local enumPtr = readPtr(propAddr + off.Byte_Enum)
        if enumPtr ~= nil then
            spec.enum = objName(enumPtr)
        end
    end
    return spec
end

-- Collects a UStruct's own serialisable FProperties (ChildProperties linked list by Next).
local function structProps(structAddr)
    local off = S.off
    local props = {}
    local node = readPtr(structAddr + off.Struct_ChildProps)
    local guard = 0
    while node ~= nil and tonumber(node) ~= 0 and guard < 4000 do
        guard = guard + 1
        local fclass = readPtr(node + off.FField_Class)
        if fclass ~= nil then
            local tname = decodeName(fclass + off.FFieldClass_Name)
            if tname ~= nil and K.PTYPE[tname] ~= nil then
                local name = decodeName(node + off.FField_Name)
                local arrayDim = readU32(node + off.FProp_ArrayDim) or 1
                if arrayDim < 1 or arrayDim > 4096 then
                    arrayDim = 1
                end
                if name ~= nil then
                    props[#props + 1] = { name = name, arrayDim = arrayDim, type = propType(node, 0) }
                end
            end
        end
        node = readPtr(node + off.FField_Next)
    end
    return props
end

local function enumEntries(enumAddr)
    local off = S.off
    local arrAddr = enumAddr + off.UEnum_Names
    local dataPtr = readPtr(arrAddr)
    local num = readU32(arrAddr + 8)
    local entries = {}
    if dataPtr == nil or num == nil or num <= 0 or num > 100000 then
        return entries
    end
    for i = 0, num - 1 do
        local elem = dataPtr + i * off.UEnum_Elem
        local nm = decodeName(elem)
        local val = readI64(elem + 8)
        if nm ~= nil then
            -- UEnum stores "Enum::Entry"; usmap wants the short entry name.
            local short = nm:match("::([^:]+)$") or nm
            entries[#entries + 1] = { name = short, value = val or (#entries) }
        end
    end
    return entries
end

-- Walk -------------------------------------------------------------------------
-- Class names that identify a UStruct we want (UClass / UScriptStruct families) and a UEnum.
local STRUCT_CLASSES = {
    Class = true, ScriptStruct = true, BlueprintGeneratedClass = true,
    UserDefinedStruct = true, WidgetBlueprintGeneratedClass = true,
    AnimBlueprintGeneratedClass = true, DynamicClass = true,
}
local ENUM_CLASSES = { Enum = true, UserDefinedEnum = true }

local function walkQuantum()
    local off = S.off
    local arr = S.objArray
    local deadline = nowMs() + S.scanBudgetMs
    local i = S.cursor
    local sinceCheck = 0
    while i < arr.num do
        local objAddr = objectAt(i)
        if objAddr ~= nil and tonumber(objAddr) ~= 0 then
            local cname = objClassName(objAddr)
            if cname ~= nil then
                if STRUCT_CLASSES[cname] then
                    local name = objName(objAddr)
                    if name ~= nil and S.seenStruct[name] == nil then
                        S.seenStruct[name] = true
                        local superPtr = readPtr(objAddr + off.Struct_Super)
                        local superName = superPtr ~= nil and tonumber(superPtr) ~= 0 and objName(superPtr) or nil
                        S.structList[#S.structList + 1] = { name = name, super = superName, props = structProps(objAddr) }
                        S.structs = S.structs + 1
                    end
                elseif ENUM_CLASSES[cname] then
                    local name = objName(objAddr)
                    if name ~= nil and S.seenEnum[name] == nil then
                        S.seenEnum[name] = true
                        S.enumList[#S.enumList + 1] = { name = name, entries = enumEntries(objAddr) }
                        S.enums = S.enums + 1
                    end
                end
            end
        end
        i = i + 1
        S.objScanned = S.objScanned + 1
        sinceCheck = sinceCheck + 1
        if sinceCheck >= K.CHECK_EVERY then
            sinceCheck = 0
            if nowMs() >= deadline then
                S.cursor = i
                return "more"
            end
        end
    end
    S.cursor = i
    return "done"
end

-- Raw layout dump (fix #12) ----------------------------------------------------
-- Format len bytes from addr as an offset/hex/ascii listing (16 per line). Reads in SCAN_CHUNK
-- slices via RPM, so an unreadable tail just truncates the block instead of faulting.
local function hexDump(addr, len)
    local lines, done = {}, 0
    while done < len do
        local want = len - done
        if want > K.SCAN_CHUNK then want = K.SCAN_CHUNK end
        local got = readChunk(addr + done, want)
        local hs = S.ffi.string(S.scanBuf, got)
        for o = 0, got - 1, 16 do
            local hexp, asc = {}, {}
            for j = 0, 15 do
                if o + j < got then
                    local b = hs:byte(o + j + 1)
                    hexp[#hexp + 1] = string.format("%02X", b)
                    asc[#asc + 1] = (b >= 32 and b < 127) and string.char(b) or "."
                end
            end
            lines[#lines + 1] = string.format("  +%03X  %-47s  %s", done + o,
                table.concat(hexp, " "), table.concat(asc))
        end
        if got < want then break end
        done = done + got
    end
    return table.concat(lines, "\n")
end

-- One-pass raw dump of everything needed to calibrate the remaining offsets (objarray stride/base,
-- UStruct layout, FField/FProperty layout), written unconditionally. Nothing has to parse: the peer
-- derives the offsets offline from the hex plus whatever already decodes via the located pool.
local function sampleDump()
    local off = S.off
    local arr = S.objArray

    -- 1) The FUObjectItem array located on the heap by exact anchor address. Dump the slot address, the
    --    derived stride, the reconstructed chunk base/num, the exact anchor cell offsets, and 256 bytes
    --    of hex around both the matched cell and the chunk base (peer #4).
    do
        local cell = tonumber(arr.cell)
        local base = tonumber(arr.items)
        local stride = arr.itemSize
        local lines = {
            "[AbsruUsmapDump] objarray raw (heap, exact-address) @ " .. stampNow(),
            string.format("cell(slot)=0x%X stride=0x%X idx0=%s", cell, stride, tostring(arr.idx0)),
            string.format("chunk base=0x%X live num=%s", base, tostring(arr.num)),
            string.format("anchor Object addr=0x%X  anchor[2] addr=%s", S.anchorObjAddr or 0,
                (S.seeds[2] and string.format("0x%X", tonumber(S.seeds[2].addr) or 0)) or "nil"),
            "exact anchor matches in chunk = " .. tostring(arr.confirms) .. "  (",
        }
        for _, s in ipairs(S.seeds) do
            lines[#lines + 1] = string.format("    %-12s 0x%X  cell_off=%s", s.name, tonumber(s.addr) or 0,
                arr.matches and arr.matches[s.name] and string.format("0x%X", arr.matches[s.name]) or "-")
        end
        lines[#lines + 1] = ")"
        lines[#lines + 1] = ""
        local winBefore = cell - 0x80
        if winBefore < base then winBefore = base end
        lines[#lines + 1] = string.format("256 bytes around cell (from 0x%X):", winBefore)
        lines[#lines + 1] = hexDump(winBefore, 256)
        lines[#lines + 1] = ""
        lines[#lines + 1] = string.format("chunk base 0x%X 256 bytes:", base)
        lines[#lines + 1] = hexDump(base, 256)
        lines[#lines + 1] = ""
        pcall(writeFile, "usmap_arr.txt", table.concat(lines, "\n"))
    end

    -- 2) ~5 distinct live objects (class ptr at +0x10, name decodes via the pool).
    local samples = {}
    local lines2 = { "[AbsruUsmapDump] object samples @ " .. stampNow(), "" }
    local i, scanned = 0, 0
    while #samples < 5 and i < arr.num and scanned < 20000 do
        local objAddr = objectAt(i)
        scanned = scanned + 1
        if objAddr ~= nil and tonumber(objAddr) ~= 0 then
            local cname, classPtr = objClassName(objAddr)
            local nm = objName(objAddr)
            if cname ~= nil and nm ~= nil and classPtr ~= nil then
                samples[#samples + 1] = { addr = tonumber(objAddr), name = nm, cls = cname,
                    classPtr = tonumber(classPtr), index = i }
                lines2[#lines2 + 1] = string.format("object[%d] addr=0x%X name=%s class=%s classPtr=0x%X",
                    i, tonumber(objAddr), tostring(nm), tostring(cname), tonumber(classPtr))
                lines2[#lines2 + 1] = hexDump(tonumber(objAddr), 0x80)
                lines2[#lines2 + 1] = ""
            end
        end
        i = i + 1
    end
    pcall(writeFile, "usmap_objsample.txt", table.concat(lines2, "\n"))

    -- 3) 1-2 UStruct/UClass: raw 0x200, plus the targets of candidate Super/Children/Props pointer
    --    slots so their offsets (and 4) a child FField/FProperty) can be read off the hex.
    local STRUCTISH = { Class = true, ScriptStruct = true, Function = true,
        BlueprintGeneratedClass = true, WidgetBlueprintGeneratedClass = true }
    local lines3 = { "[AbsruUsmapDump] UStruct raw @ " .. stampNow(), "" }
    local lines4 = { "[AbsruUsmapDump] candidate child FField/FProperty targets @ " .. stampNow(), "" }
    local structsDumped = 0
    for _, s in ipairs(samples) do
        if structsDumped < 2 and (STRUCTISH[s.cls] or STRUCT_CLASSES[s.cls]) then
            structsDumped = structsDumped + 1
            lines3[#lines3 + 1] = string.format("UStruct addr=0x%X name=%s class=%s", s.addr, s.name, s.cls)
            lines3[#lines3 + 1] = hexDump(s.addr, 0x200)
            lines3[#lines3 + 1] = ""
            -- follow every aligned pointer in 0x40..0x90 and dump 0x80 of its target (Super is a
            -- UStruct*, Children a UField*, ChildProperties an FField* -> a FProperty).
            for o = 0x40, 0x90, 8 do
                local p = readPtr(s.addr + o)
                if p ~= nil then
                    local pn = tonumber(p)
                    if pn >= K.PTR_MIN and pn <= K.PTR_MAX then
                        lines4[#lines4 + 1] = string.format("from UStruct 0x%X +0x%02X -> 0x%X:", s.addr, o, pn)
                        lines4[#lines4 + 1] = hexDump(pn, 0x80)
                        lines4[#lines4 + 1] = ""
                    end
                end
            end
        end
    end
    if structsDumped == 0 then
        lines3[#lines3 + 1] = "no UStruct/UClass among the first samples (see usmap_objsample.txt)"
    end
    pcall(writeFile, "usmap_struct.txt", table.concat(lines3, "\n"))
    pcall(writeFile, "usmap_prop.txt", table.concat(lines4, "\n"))
    S.sampled = { samples = #samples, structs = structsDumped }
end

-- Struct/FField calibration dump (pivot) ---------------------------------------
-- GUObjectArray entries are obfuscated (NetEase ACE) -- a raw-pointer scan finds 0 hits even though
-- the objects and the FNamePool are plaintext. So we skip the array entirely and calibrate the
-- UStruct / FField / UEnum layout directly from LIVE PLAINTEXT type pointers (slua import -> a
-- UScriptStruct). Pure fixed-address reads plus bounded pointer-following, no memory scan. Nothing
-- is parsed in-module yet: we dump raw bytes + per-word pointer/region flags + per-slot FName
-- decode, and the offsets are derived offline from the output.

-- STEP1b ground-truth set: tiny native UScriptStructs with known fields in known order (SuperStruct
-- ~ null, pure float/int32/byte props). Each validated one is unambiguous: the known field names must
-- appear in the chain (pins the property-NAME offset), and an int32 == `size` pins PropertiesSize.
local CALIB_STRUCTS = {
    { name = "Vector", fields = { "X", "Y", "Z" }, size = 12 },
    { name = "Vector2D", fields = { "X", "Y" }, size = 8 },
    { name = "Rotator", fields = { "Pitch", "Yaw", "Roll" }, size = 12 },
    { name = "LinearColor", fields = { "R", "G", "B", "A" }, size = 16 },
}
-- STEP1d real target classes: resolved by path via slua.loadClass (the golden resolver -- GetName works
-- on the returned UClass). Same header + SuperStruct + ChildProperties-chain dump as the structs, so one
-- in-game run both calibrates offsets AND starts mapping the real types we need offline. -> usmap_class.txt
local CALIB_CLASSES = {
    "/Script/Engine.SkeletalMesh", "/Script/Engine.Skeleton", "/Script/Engine.StaticMesh",
    "/Script/Engine.Texture2D", "/Script/Engine.MaterialInstanceConstant", "/Script/Engine.MaterialInterface",
}
local CALIB_ENUMS = { "ETickingGroup", "EObjectFlags", "EComponentMobility", "ESlateVisibility" }
local CALIB_VISIT_CAP = 24     -- default bound on followed nodes across a struct chain (classes raise it)

-- Lazily sorted region index for a cheap binary-search inRegion over the full committed set.
local function regionIndex()
    if S.regIdx ~= nil then return S.regIdx end
    local idx = {}
    for _, e in ipairs(S.scanRegions or {}) do
        local b = tonumber(e.base)
        idx[#idx + 1] = { b = b, e = b + tonumber(e.size), c = e.cls or "?" }
    end
    table.sort(idx, function(x, y) return x.b < y.b end)
    S.regIdx = idx
    return idx
end

-- The class tag of the committed region containing addr, or nil if addr is in no enumerated region.
local function regionOf(addr)
    local a = tonumber(addr)
    if a == nil then return nil end
    local idx = regionIndex()
    local lo, hi = 1, #idx
    while lo <= hi do
        local mid = floor((lo + hi) / 2)
        local r = idx[mid]
        if a < r.b then hi = mid - 1
        elseif a >= r.e then lo = mid + 1
        else return r.c end
    end
    return nil
end

local function looksPtr(n)
    return n ~= nil and n >= K.PTR_MIN and n <= K.PTR_MAX and n % 4 == 0
end

-- module = exe/dll image (IMAGE, high 0x7FFx), heap = PRIVATE/MAPPED. FFieldClass descriptors live in
-- module, FProperty/FField instances and UStructs in heap -- so the tag disambiguates which slot is
-- ClassPrivate (module) vs Next/ChildProperties (heap).
local function ptrTag(n)
    if not looksPtr(n) then return "int" end
    local cls = regionOf(n)
    if cls == nil then return "ptr->(not-in-set)" end
    if cls == "IMAGE" then return "ptr->module" end
    return "ptr->heap"
end

-- slua global-function locator: a reflection fn (loadClass / dumpUObjects) lives either as a bare _G
-- name or as a method on one of the slua holder tables. Defined here (above calibrateStructs) so the
-- class dump can resolve real types by path via loadClass. All lookups pcall'd (ACE-safe).
local DUMP_API_HOLDERS = { "slua", "sluaUE", "sluaunreal", "SLUA", "UE", "UE4", "GameLua", "unreal" }

local function findSluaFn(fnName)
    local okg, g = pcall(function() return _G[fnName] end)
    if okg and type(g) == "function" then return g, "_G." .. fnName end
    for _, h in ipairs(DUMP_API_HOLDERS) do
        local okh, holder = pcall(function() return _G[h] end)
        if okh and type(holder) == "table" then
            local f
            pcall(function() f = holder[fnName] end)
            if type(f) == "function" then return f, h .. "." .. fnName end
        end
    end
    return nil
end

local function dumpCalibHeader(lines, label, base, lo, hi)
    lines[#lines + 1] = string.format("%s @ 0x%X  region=%s", label, base, regionOf(base) or "none")
    for off = lo, hi, 8 do
        local w = readPtr(base + off)
        if w == nil then
            lines[#lines + 1] = string.format("  +%03X  <unread>", off)
        else
            lines[#lines + 1] = string.format("  +%03X  0x%016X  %s", off, tonumber(w), ptrTag(tonumber(w)))
        end
    end
    lines[#lines + 1] = ""
end

-- int32 offsets in the header whose value equals `want` (= the struct byte size) -> PropertiesSize.
local function sizeCandidates(base, want, hi)
    local hits = {}
    for o = 0, hi, 4 do
        if readU32(base + o) == want then hits[#hits + 1] = string.format("+%02X", o) end
    end
    return hits
end

-- Raw FFI FName decode breakdown at fnameAddr -- DIAGNOSTIC ONLY, never gates a dump (STEP1c). Shows
-- the comparison index, which NamePool block it lands in, the within-block offset, the entry pointer
-- and header, and the decode result (or "?"), so a multi-block GNames decode bug is fixable offline.
local function fnameDiag(fnameAddr)
    local comp = readU32(fnameAddr)
    if comp == nil then return "comp=<unread>" end
    local off = S.off
    local bb = off.Name_BlockBits or 16
    local block = floor(comp / (2 ^ bb))
    local within = comp % (2 ^ bb)
    local blockPtr = S.gnames ~= nil and readPtr(S.gnames + off.Name_Blocks + block * 8) or nil
    local entryAddr = blockPtr ~= nil and (tonumber(blockPtr) + within * off.Name_Stride) or nil
    local hdr = entryAddr ~= nil and readU16(entryAddr) or nil
    local len = hdr ~= nil and floor(hdr / (2 ^ off.Name_HdrShift)) or nil
    return string.format("comp=0x%X blk=%d within=0x%X blockPtr=%s entry=%s hdr=%s len=%s decode=%s",
        comp, block, within,
        blockPtr ~= nil and string.format("0x%X", tonumber(blockPtr)) or "nil",
        entryAddr ~= nil and string.format("0x%X", entryAddr) or "nil",
        hdr ~= nil and string.format("0x%X", hdr) or "nil",
        tostring(len), tostring(decodeName(fnameAddr)))
end

-- Follow a candidate node (FField / FProperty / FFieldClass / sub-UStruct): dump raw 0x40, print a
-- per-slot FName DIAGNOSTIC at every 8-aligned slot whose dword reads as a plausible comparison index
-- (NamePrivate shows up as X/Y/Z on a property chain; a "?" decode is still printed with its raw
-- breakdown), and for each pointer slot: if it targets module, resolve the target's +0x18 name (= the
-- property TYPE, FloatProperty -> pins ClassPrivate); if it targets heap, recurse (chases Next /
-- ChildProperties). Bounded by depth, a visited set (cycles) and CALIB_VISIT_CAP.
local function followCalibNode(lines, addr, depth, visited)
    local a = tonumber(addr)
    local cap = visited.cap or CALIB_VISIT_CAP
    -- STEP1d: depth is NOT the chain limiter -- a property Next-chain of N nodes recurses N deep, so a
    -- shallow depth>6 cut (STEP1b) silently dropped long chains. Bound work by the node cap + visited set
    -- instead; depth only guards against pathological recursion and caps the indentation.
    if a == nil or depth > cap + 4 or visited[a] or regionOf(a) == nil then return end
    if visited.n >= cap then return end
    visited[a] = true
    visited.n = visited.n + 1
    local pad = string.rep("  ", math.min(depth, 10))
    -- STEP1f: the FField-chain walk passes an explicit span (nodes are ~0x40); otherwise the struct root
    -- (depth 0) needs the full header window to reach the field-list heads, deeper nodes a tighter one.
    local span = visited.span or ((depth == 0) and 0x90 or 0x38)
    lines[#lines + 1] = string.format("%snode 0x%X depth=%d region=%s", pad, a, depth, regionOf(a))
    lines[#lines + 1] = hexDump(a, span + 8)
    for o = 0, span, 8 do
        local comp = readU32(a + o)
        if comp ~= nil and comp > 0 and comp < 0x4000000 then
            lines[#lines + 1] = string.format("%s  name? +%02X %s", pad, o, fnameDiag(a + o))
            local dec = decodeName(a + o)
            if dec ~= nil and #dec >= 1 and #dec <= 64 and dec:match("^[%w_]+$") and S.calibNames ~= nil then
                S.calibNames[dec] = true
            end
        end
    end
    for o = 0, span, 8 do
        local w = readPtr(a + o)
        local n = w ~= nil and tonumber(w) or nil
        if looksPtr(n) then
            local cls = regionOf(n)
            if cls == "IMAGE" then
                local tn = decodeName(n + S.off.Obj_Name) -- FFieldClass name at +0x18 = property type
                lines[#lines + 1] = string.format("%s  +%02X ptr->module 0x%X type@+18=%s", pad, o, n, tostring(tn))
            elseif cls ~= nil then
                lines[#lines + 1] = string.format("%s  +%02X ptr->heap 0x%X", pad, o, n)
                followCalibNode(lines, n, depth + 1, visited)
            end
        end
    end
end

-- STEP1e: the slua tostring/loadClass address is a BOXED WRAPPER, not the engine UObject. Proof from
-- usmap_class.txt: wrapper+0x00 is not a vtable, wrapper+0x18 is a constant 0x43 (not an FName), and the
-- ASCII "UClass: <addr>" literal sits at wrapper+0x38. The real UObject pointer is stored at wrapper+0x10
-- -- dereffing it gave the six class names that decoded CLEANLY via GNames (the STEP1d "super? +10"
-- lines). So: realAddr = *(u64*)(wrapper+0x10); the real object's NamePrivate is at +0x18 and decodes
-- correctly; everything (SuperStruct, ChildProperties, chain) must be walked from realAddr, not wrapper.
local WRAP_REAL_OFF = 0x10

-- STEP1f: UStruct offsets LOCKED from the real-object headers (Vector/Vector2D/Rotator/LinearColor all
-- agree): ClassPrivate +0x10, NamePrivate +0x18, Outer +0x20, UField::Next +0x28, SuperStruct +0x40,
-- Children (UField*) +0x48, ChildProperties (FField*) +0x50, PropertiesSize (int32) +0x58. The property
-- walk must start at real+0x50 (NOT real, whose +0x10 is ClassPrivate -> the UScriptStruct metaclass).
local OFF_SUPER, OFF_CHILDREN, OFF_CHILDPROPS, OFF_PROPSIZE = 0x40, 0x48, 0x50, 0x58

local function realFromWrapper(wrapperAddr)
    local p = readPtr(wrapperAddr + WRAP_REAL_OFF)
    return (p ~= nil) and tonumber(p) or nil
end

-- Resolve an anchor by name, deref the wrapper to the real UObject, and GATE by decoding real+0x18 via
-- GNames and asserting it equals GetName()/the expected name. Retries import up to 3x. Returns
-- realAddr, label, accepted(bool), wrapperAddr, decodedName. A test hook (S.calibResolver) injects.
local function resolveValidated(name)
    if S.calibResolver ~= nil then return S.calibResolver(name) end
    local lastReal, lastName, lastWrap
    for _ = 1, 3 do
        local cls = importSafe(name)
        if cls ~= nil then
            local wa = rawAddr(cls)
            local gname = objectName(cls) -- GetName(): string for UClass, nil for UScriptStruct wrapper
            if wa ~= nil then
                local wrapper = tonumber(wa)
                local real = realFromWrapper(wrapper)
                lastWrap = wrapper
                if real ~= nil then lastReal = real end
                if type(gname) == "string" then lastName = gname end
                local expect = (type(gname) == "string") and gname or name
                local dec = (real ~= nil) and decodeName(real + S.off.Obj_Name) or nil
                if real ~= nil and dec == expect then
                    return real, gname or dec, true, wrapper, dec
                end
            end
        end
    end
    return lastReal, lastName, false, lastWrap, (lastReal ~= nil and decodeName(lastReal + S.off.Obj_Name) or nil)
end

-- STEP1f: walk the FField property chain from real+0x50 (ChildProperties head), NOT the struct root.
-- The head and every node is an FField; followCalibNode decodes the FName at each 8-slot (pins FField
-- NamePrivate), resolves each module-ptr to its +0x18 name (pins FField ClassPrivate -> type name) and
-- recurses heap ptrs (chases Next + inner-type refs). real is pre-seeded visited so a node's Owner
-- back-ptr is not re-walked. Node span 0x40 (one FField).
local function walkProps(pLines, real, cap, visited)
    visited = visited or { n = 0, cap = cap or 24, span = 0x40 }
    visited[real] = true
    local head = readPtr(real + OFF_CHILDPROPS)
    local hn = head ~= nil and tonumber(head) or nil
    pLines[#pLines + 1] = string.format("  ChildProperties @ real+0x%X = %s  (PropertiesSize@+0x%X=%s)",
        OFF_CHILDPROPS, hn and string.format("0x%X", hn) or "nil", OFF_PROPSIZE,
        tostring(readU32(real + OFF_PROPSIZE)))
    if looksPtr(hn) and regionOf(hn) ~= nil and regionOf(hn) ~= "IMAGE" then
        followCalibNode(pLines, hn, 0, visited)
    end
    return visited
end

-- Class property list: walk ChildProperties at each level, then climb SuperStruct (+0x40) to collect
-- inherited properties up to the root (null super). One shared visited table caps total nodes + guards
-- cycles across the whole inheritance chain.
local function walkClassProps(pLines, real, cap)
    local visited = { n = 0, cap = cap or 120, span = 0x40 }
    local cur, guard = real, 0
    while cur ~= nil and regionOf(cur) ~= nil and guard < 40 and visited.n < visited.cap do
        visited[cur] = true -- do not let a property's Owner back-ptr re-walk the owning struct
        local nm = decodeName(cur + S.off.Obj_Name)
        local head = readPtr(cur + OFF_CHILDPROPS)
        local hn = head ~= nil and tonumber(head) or nil
        pLines[#pLines + 1] = string.format("  [lvl %d] %s real 0x%X  ChildProps@+0x50=%s PropSize@+0x58=%s",
            guard, tostring(nm), cur, hn and string.format("0x%X", hn) or "nil",
            tostring(readU32(cur + OFF_PROPSIZE)))
        if looksPtr(hn) and regionOf(hn) ~= nil and regionOf(hn) ~= "IMAGE" then
            followCalibNode(pLines, hn, 0, visited)
        end
        local sup = readPtr(cur + OFF_SUPER)
        local sn = sup ~= nil and tonumber(sup) or nil
        cur = (looksPtr(sn) and regionOf(sn) ~= nil and regionOf(sn) ~= "IMAGE") and sn or nil
        guard = guard + 1
    end
    return visited
end

-- STEP1e/f class dump: loadClass gives the WRAPPER; deref wrapper+0x10 to the real UClass, validate its
-- +0x18 decode == GetName(), dump the real header, then walk its property list from +0x50 climbing the
-- SuperStruct chain. Everything walks from realAddr; the wrapper is only the box we unwrap.
local function dumpTargetClass(sLines, pLines, lc, path)
    local ok, cls = pcall(lc, path)
    if not ok or cls == nil then
        sLines[#sLines + 1] = string.format("  %-44s loadClass -> %s", path,
            ok and "nil" or ("ERR " .. tostring(cls):gsub("%s+", " "):sub(1, 100)))
        return false
    end
    local wrapper = rawAddr(cls)
    local gname = objectName(cls)
    if wrapper == nil then
        sLines[#sLines + 1] = string.format("  %-44s loadClass OK GetName=%s wrapper=nil", path, tostring(gname))
        return false
    end
    wrapper = tonumber(wrapper)
    local real = realFromWrapper(wrapper)
    local dec = (real ~= nil) and decodeName(real + S.off.Obj_Name) or nil
    local accepted = (real ~= nil) and (dec == gname)
    sLines[#sLines + 1] = string.format("  %-44s GetName=%s wrapper=0x%X real=%s decoded@+18=%s  %s", path,
        tostring(gname), wrapper, real ~= nil and string.format("0x%X", real) or "nil", tostring(dec),
        accepted and "ACCEPT" or "CHECK")
    if real == nil then return false end
    dumpCalibHeader(sLines, "UClass " .. tostring(gname) .. "  (" .. path .. ")  real", real, 0, 0xA0)
    -- SuperStruct chain via the LOCKED +0x40 offset, named at each level (inheritance).
    local sc, sguard = real, 0
    while sc ~= nil and regionOf(sc) ~= nil and sguard < 12 do
        local sup = readPtr(sc + OFF_SUPER)
        local sn = sup ~= nil and tonumber(sup) or nil
        if looksPtr(sn) and regionOf(sn) ~= nil and regionOf(sn) ~= "IMAGE" then
            sLines[#sLines + 1] = string.format("    super[+0x40] lvl%d -> 0x%X name@+18=%s", sguard + 1, sn,
                tostring(decodeName(sn + S.off.Obj_Name)))
            sc = sn
        else
            sc = nil
        end
        sguard = sguard + 1
    end
    sLines[#sLines + 1] = ""
    pLines[#pLines + 1] = string.format("=== %s  %s  real 0x%X (wrapper 0x%X) ===", tostring(gname), path, real, wrapper)
    walkClassProps(pLines, real, 120)
    pLines[#pLines + 1] = ""
    return true
end

-- UEnum dump: header [0x00..0x80], then locate the Names TArray (a heap ptr with a plausible count 8
-- bytes later) and dump its first entries raw at both candidate strides (0x10 = FName+int64 pair,
-- 0x08 = FName only) so the Names offset + entry stride can be read off offline.
local function dumpEnum(lines, name, base)
    lines[#lines + 1] = string.format("UEnum %s @ 0x%X region=%s", name, base, regionOf(base) or "none")
    lines[#lines + 1] = hexDump(base, 0x80)
    for o = 0, 0x78, 8 do
        local p = readPtr(base + o)
        local pn = p ~= nil and tonumber(p) or nil
        if looksPtr(pn) then
            local cls = regionOf(pn)
            if cls ~= nil and cls ~= "IMAGE" then
                local cnt = readU32(base + o + 8)
                if cnt ~= nil and cnt >= 1 and cnt <= 4096 then
                    lines[#lines + 1] = string.format("  Names? +%02X ptr=0x%X count@+%02X=%d", o, pn, o + 8, cnt)
                    lines[#lines + 1] = hexDump(pn, 0x40)
                    for _, stride in ipairs({ 0x10, 0x8 }) do
                        local ents = {}
                        for i = 0, 2 do ents[#ents + 1] = tostring(decodeName(pn + i * stride)) end
                        lines[#lines + 1] = string.format("    stride 0x%X first3: %s", stride, table.concat(ents, " | "))
                    end
                end
            end
        end
    end
    lines[#lines + 1] = ""
end

-- One-pass STEP1b calibration dump: resolve each tiny ground-truth struct with the validation gate,
-- dump every VALIDATED one's header + field chains, and dump one native UEnum's Names array. Nothing
-- is parsed in-module; the offsets are read off the output offline.
local function calibrateStructs()
    S.regIdx = nil
    S.calibNames = {}
    local sLines = {
        "[AbsruUsmapDump] STEP1e real-UObject UStruct/UEnum calibration @ " .. stampNow(),
        "regions=" .. tostring(S.scanRegions and #S.scanRegions or 0)
            .. "  gnames=" .. (S.gnames ~= nil and string.format("0x%X", tonumber(S.gnames)) or "nil"),
        "realAddr = *(u64*)(wrapper+0x10); header dumped from real, +0x18=NamePrivate",
        "word format: +off  <8-byte hex>  (ptr->module | ptr->heap | ptr->(not-in-set) | int)",
        "anchor verdicts:",
    }
    local pLines = { "[AbsruUsmapDump] STEP1e followed FField/property chains (from real UObject) @ " .. stampNow(),
        "each node: raw 0x40, FName decoded at every 8-aligned slot, module-ptr resolved to its +0x18 type name",
        "", }

    local accepted = 0
    for _, spec in ipairs(CALIB_STRUCTS) do
        local real, gname, ok, wrapper, dec = resolveValidated(spec.name)
        sLines[#sLines + 1] = string.format("  %-12s wrapper=%s real=%s decoded@+18=%s GetName=%s  %s", spec.name,
            wrapper ~= nil and string.format("0x%X", wrapper) or "nil",
            real ~= nil and string.format("0x%X", real) or "nil", tostring(dec), tostring(gname),
            ok and "ACCEPT" or "CHECK")
        -- Dump whenever the real object resolved -- a decode mismatch may be the multi-block GNames bug,
        -- not a bad anchor, so we keep the data and let the chain's field names confirm correctness.
        if real ~= nil then
            if ok then accepted = accepted + 1 end
            if type(dec) == "string" and S.calibNames ~= nil then S.calibNames[dec] = true end
            sLines[#sLines + 1] = "    FName diag @ real+0x18: " .. fnameDiag(real + S.off.Obj_Name)
            sLines[#sLines + 1] = ""
            dumpCalibHeader(sLines, "UScriptStruct " .. spec.name .. " fields={" .. table.concat(spec.fields, ",")
                .. "} size=" .. spec.size .. "  real", real, 0, 0x90)
            local scn = sizeCandidates(real, spec.size, 0x90)
            sLines[#sLines + 1] = "  PropertiesSize? int32==" .. spec.size .. " at: "
                .. (#scn > 0 and table.concat(scn, " ") or "none") .. "  (locked +0x58="
                .. tostring(readU32(real + OFF_PROPSIZE)) .. ")"
            sLines[#sLines + 1] = ""
            pLines[#pLines + 1] = string.format("=== %s real 0x%X  expect fields %s (walk +0x50 chain) ===",
                spec.name, real, table.concat(spec.fields, ","))
            walkProps(pLines, real, 24)
            pLines[#pLines + 1] = ""
        end
    end

    -- STEP1d: real target classes via loadClass -> header + SuperStruct + ChildProperties chain. Same
    -- run calibrates offsets AND starts mapping the types we need offline. -> usmap_class.txt.
    local cHdr = { "[AbsruUsmapDump] STEP1e target UClass headers (real = *(u64*)(wrapper+0x10)) @ " .. stampNow(),
        "word format: +off  <8-byte hex>  (ptr->module | ptr->heap | ptr->(not-in-set) | int)", "" }
    local cChain = { "[AbsruUsmapDump] STEP1e target UClass ChildProperties chains (from real UObject) @ " .. stampNow(),
        "each node: raw 0x40, FName at every 8-aligned slot, module-ptr resolved to its +0x18 type name", "" }
    local classesDumped = 0
    local lc, lcw = findSluaFn("loadClass")
    if lc == nil then
        cHdr[#cHdr + 1] = "loadClass: NOT FOUND on " .. table.concat(DUMP_API_HOLDERS, "/") .. " or _G -- cannot resolve target classes"
    else
        cHdr[#cHdr + 1] = "loadClass found at " .. lcw
        cHdr[#cHdr + 1] = ""
        for _, path in ipairs(CALIB_CLASSES) do
            if dumpTargetClass(cHdr, cChain, lc, path) then classesDumped = classesDumped + 1 end
        end
    end
    pcall(writeFile, "usmap_class.txt", table.concat(cHdr, "\n") .. "\n\n---- CHAINS ----\n" .. table.concat(cChain, "\n"))

    local enumDumped = nil
    for _, en in ipairs(CALIB_ENUMS) do
        local cls = importSafe(en)
        if cls ~= nil then
            local wa = rawAddr(cls)
            local addr = wa ~= nil and realFromWrapper(tonumber(wa)) or nil -- deref wrapper+0x10 to real UEnum
            if addr ~= nil then
                dumpEnum(sLines, en, addr)
                enumDumped = en
                break
            end
        end
    end
    if enumDumped == nil then
        sLines[#sLines + 1] = "no native UEnum imported (tried " .. table.concat(CALIB_ENUMS, ", ") .. ")"
    end

    pcall(writeFile, "usmap_struct.txt", table.concat(sLines, "\n"))
    pcall(writeFile, "usmap_prop.txt", table.concat(pLines, "\n"))
    S.calib = { structs = accepted, enum = enumDumped, names = S.calibNames, classes = classesDumped }
end

-- slua-unreal reflection probe (PRIORITY PATH) ---------------------------------
-- slua-unreal exists to expose UObject/UStruct reflection to Lua, so BEFORE walking raw memory we
-- probe what the Lua-level API already gives us for an import()-ed struct/class value: its Lua type,
-- metatable + __index keys, pairs() enumeration, and the result of every known reflection accessor.
-- If any of them yields a property list (name+type) straight from the engine, we can build the usmap
-- with no offset-guessing. Pure introspection (type/getmetatable/pairs/pcall'd method calls), no
-- memory scan, no side effects. Findings go to usmap_slua.txt; the FFI walk remains the fallback.

local SLUA_METHODS = {
    "GetName", "GetFName", "GetClass", "GetSuperStruct", "GetSuper", "GetOuter", "GetDefaultObject",
    "GetCppForm", "GetStructureSize", "GetPropertiesSize", "GetStructSize", "GetSize",
    "GetFieldCount", "NumProperties", "GetProperties", "GetPropertyList", "PropertyList", "Properties",
    "GetFields", "Fields", "GetChildProperties", "EnumerateProperties", "GetProperty", "GetFieldNames",
    "GetParent", "ToTable", "Dump",
}
local SLUA_GLOBALS = {
    "slua", "sluaUE", "sluaunreal", "SLUA", "UE", "UE4", "GameLua", "unreal", "Unreal",
    "import", "Import", "GObjects", "GUObjectArray", "FName", "UClass", "UStruct", "reflection",
}

-- Enumerate a table/userdata via pairs(), returning (ok, count, sampleLines). pcall'd because pairs
-- over a userdata without __pairs raises.
local function enumPairs(v, cap)
    return pcall(function()
        local c, sm = 0, {}
        for k, val in pairs(v) do
            c = c + 1
            if c <= (cap or 20) then
                -- include a short value preview, not just the Lua type -- so a property descriptor's
                -- tostring (which may carry the UE field/type name) is visible in this one pass.
                local preview = ""
                if type(val) ~= "function" then
                    preview = ":" .. (tostring(val):gsub("[\r\n\t]", " "):sub(1, 60))
                end
                sm[#sm + 1] = tostring(k) .. "=" .. type(val) .. preview
            end
        end
        return c, sm
    end)
end

local function probeValue(lines, label, v)
    lines[#lines + 1] = "=== " .. label .. " ==="
    lines[#lines + 1] = "type=" .. type(v)
    if v == nil then
        lines[#lines + 1] = "(import returned nil)"
        lines[#lines + 1] = ""
        return
    end
    local okts, ts = pcall(tostring, v)
    lines[#lines + 1] = "tostring=" .. (okts and clip120(ts) or "<err>")

    local mt
    pcall(function() mt = getmetatable(v) end)
    if type(mt) == "table" then
        local keys = {}
        for k, mv in pairs(mt) do keys[#keys + 1] = tostring(k) .. "(" .. type(mv) .. ")" end
        table.sort(keys)
        lines[#lines + 1] = "metatable keys (" .. #keys .. "): " .. table.concat(keys, ", ")
        local idx = rawget(mt, "__index")
        lines[#lines + 1] = "__index type=" .. type(idx)
        if type(idx) == "table" then
            local ik = {}
            for k, iv in pairs(idx) do ik[#ik + 1] = tostring(k) .. "(" .. type(iv) .. ")" end
            table.sort(ik)
            local s = table.concat(ik, ", ")
            if #s > 2000 then s = s:sub(1, 2000) .. "..." end
            lines[#lines + 1] = "__index keys (" .. #ik .. "): " .. s
        end
    else
        lines[#lines + 1] = "metatable=" .. type(mt)
    end

    local okp, cnt, sample = enumPairs(v, 24)
    if okp then
        lines[#lines + 1] = "pairs() count=" .. tostring(cnt) .. "  sample: " .. table.concat(sample or {}, ", ")
    else
        lines[#lines + 1] = "pairs() error: " .. clip120(tostring(cnt))
    end

    for _, m in ipairs(SLUA_METHODS) do
        local fn
        pcall(function() fn = v[m] end)
        if type(fn) == "function" then
            local okc, res = pcall(fn, v)
            if okc then
                lines[#lines + 1] = "  ." .. m .. "() -> " .. type(res) .. ": " .. clip120(tostring(res))
                if type(res) == "table" or type(res) == "userdata" then
                    local oke, c2, sm2 = enumPairs(res, 16)
                    if oke then
                        lines[#lines + 1] = "      enumerate -> count=" .. tostring(c2)
                            .. "  " .. table.concat(sm2 or {}, ", ")
                    end
                end
            else
                lines[#lines + 1] = "  ." .. m .. "() ERROR " .. clip120(tostring(res))
            end
        end
    end
    lines[#lines + 1] = ""
end

local function probeSlua()
    local lines = {
        "[AbsruUsmapDump] slua-unreal reflection probe @ " .. stampNow(),
        "goal: does the Lua API expose a struct's property list (name+type) with no raw offsets?",
        "",
    }
    -- Reachable reflection globals / entry points.
    lines[#lines + 1] = "-- reflection globals --"
    for _, g in ipairs(SLUA_GLOBALS) do
        local okg, gv = pcall(function() return _G[g] end)
        if okg and gv ~= nil then
            lines[#lines + 1] = "global " .. g .. " = " .. type(gv)
            if type(gv) == "table" then
                local _, c, sm = enumPairs(gv, 30)
                lines[#lines + 1] = "    keys(" .. tostring(c) .. "): " .. table.concat(sm or {}, ", ")
            end
        end
    end
    lines[#lines + 1] = ""

    -- The two anchors the peer asked for: a UScriptStruct (Vector) and a UClass (Actor).
    probeValue(lines, "import('Vector')", importSafe("Vector"))
    local actor = importSafe("Actor")
    probeValue(lines, "import('Actor')", actor)
    -- A UClass may route reflection through its CDO.
    if actor ~= nil then
        local okc, cdo = U.callMethod(actor, "GetDefaultObject")
        if okc and cdo ~= nil then probeValue(lines, "import('Actor'):GetDefaultObject()", cdo) end
    end

    pcall(writeFile, "usmap_slua.txt", table.concat(lines, "\n"))
    S.sluaProbed = true
end

-- slua object-enumeration API probe (STEP1c) -----------------------------------
-- Tests whether the sanctioned slua API hands us the full object list and resolves types by path,
-- which would bypass the encrypted GUObjectArray entirely. Pure pcall'd calls; findings -> usmap_dump.txt.

local function probeDumpApi()
    local lines = { "[AbsruUsmapDump] slua object-enumeration / loadClass probe @ " .. stampNow(), "" }

    local fn, where = findSluaFn("dumpUObjects")
    if fn ~= nil then
        lines[#lines + 1] = "dumpUObjects found at " .. where
        local ok, res = pcall(fn)
        lines[#lines + 1] = "  call ok=" .. tostring(ok) .. "  ret type=" .. type(res)
        if ok and type(res) == "table" then
            local c, sm, first = 0, {}, nil
            for k, v in pairs(res) do
                c = c + 1
                if first == nil then first = v end
                if c <= 20 then
                    sm[#sm + 1] = tostring(k) .. "=" .. type(v) .. ":"
                        .. (tostring(v):gsub("[\r\n\t]", " "):sub(1, 50))
                end
            end
            lines[#lines + 1] = "  count=" .. c
            for _, s in ipairs(sm) do lines[#lines + 1] = "    " .. s end
            if first ~= nil then
                lines[#lines + 1] = "  first entry GetName=" .. tostring(objectName(first))
                    .. " GetClass=" .. tostring(className(first))
            end
        elseif ok then
            lines[#lines + 1] = "  ret=" .. (tostring(res):gsub("[\r\n\t]", " "):sub(1, 200))
            lines[#lines + 1] = "  (non-table -> it may have written to a file/log; check Saved/Logs/C7.log)"
        else
            lines[#lines + 1] = "  error: " .. tostring(res):sub(1, 200)
        end
    else
        lines[#lines + 1] = "dumpUObjects: not found on " .. table.concat(DUMP_API_HOLDERS, "/") .. " or _G"
    end
    lines[#lines + 1] = ""

    local lc, lcw = findSluaFn("loadClass")
    if lc ~= nil then
        lines[#lines + 1] = "loadClass found at " .. lcw
        for _, path in ipairs({ "/Script/Engine.SkeletalMesh", "/Script/Engine.Texture2D",
            "/Script/Engine.MaterialInstanceConstant" }) do
            local ok, cls = pcall(lc, path)
            if ok and cls ~= nil then
                lines[#lines + 1] = string.format("  loadClass('%s') -> %s GetName=%s GetClass=%s", path,
                    type(cls), tostring(objectName(cls)), tostring(className(cls)))
            else
                lines[#lines + 1] = string.format("  loadClass('%s') -> %s", path,
                    ok and "nil" or ("ERR " .. tostring(cls):sub(1, 120)))
            end
        end
    else
        lines[#lines + 1] = "loadClass: not found"
    end

    pcall(writeFile, "usmap_dump.txt", table.concat(lines, "\n"))
    S.dumpApiProbed = true
end

-- Progress / probe files -------------------------------------------------------

local function writeProbe()
    local off = S.off
    local lines = {
        "[AbsruUsmapDump] probe",
        "at=" .. stampNow(),
        "phase=" .. tostring(S.phase),
        "ffi=" .. tostring(S.ffi ~= nil),
        "seeds=" .. tostring(S.seeds and #S.seeds or 0),
    }
    -- Per-seed detail (written even when seeds=0) -- shows this build's real tostring format,
    -- the parsed address and how it was obtained, so a failing anchor can be calibrated.
    if S.seedDiag ~= nil then
        for _, rec in ipairs(S.seedDiag) do
            lines[#lines + 1] = "  seed " .. tostring(rec.name)
                .. " import=" .. tostring(rec.imported)
                .. " via=" .. tostring(rec.via)
                .. " addr=" .. tostring(rec.addr)
                .. " gname=" .. tostring(rec.gname)
            lines[#lines + 1] = "    tostring=" .. tostring(rec.raw)
            if rec.cdo ~= nil then
                lines[#lines + 1] = "    cdo " .. tostring(rec.cdo)
            end
        end
    end
    -- Address-like accessors slua exposes on the first class (candidates for rawAddr).
    if S.anchorMeta ~= nil then
        local hits = {}
        for _, key in ipairs(S.anchorMeta) do
            local lk = tostring(key):lower()
            if lk:find("addr") or lk:find("ptr") or lk:find("pointer")
                or lk:find("cpp") or lk:find("handle") then
                hits[#hits + 1] = key
            end
        end
        lines[#lines + 1] = "anchor_meta_keys=" .. tostring(#S.anchorMeta)
            .. " address_like=" .. (#hits > 0 and table.concat(hits, ",") or "none")
        -- Full key list (clipped) so the right accessor is visible if the heuristic missed it.
        local all = table.concat(S.anchorMeta, ",")
        if #all > 1500 then all = all:sub(1, 1500) .. "..." end
        lines[#lines + 1] = "  anchor_meta_all=" .. all
    end
    -- UObject offset calibration table (fix #5): per candidate offset, the comp read on the three
    -- anchors and whether it looks like an FName index / pointer -- this is how Obj_Name is chosen.
    if S.offTable ~= nil then
        for _, l in ipairs(S.offTable) do
            lines[#lines + 1] = l
        end
    end
    -- GNames calibration state: which sub-step, how many name anchors, resolved layout.
    if S.anchorComp ~= nil then
        lines[#lines + 1] = "anchor=" .. tostring(S.anchorName)
            .. " comp=" .. tostring(S.anchorComp)
            .. " gstep=" .. tostring(S.gstep)
            .. " name_hits=" .. tostring(S.nameHits and #S.nameHits or 0)
    end
    -- Per-anchor decode breakdown from the anchor's own block base (no pool struct needed for
    -- block-0 names): shows where a 2nd/3rd anchor stops decoding, so a miss points at the cause.
    if S.anchorStride ~= nil or S.anchorBlock0 ~= nil then
        lines[#lines + 1] = "anchor_calib stride=" .. tostring(S.anchorStride)
            .. " shift=" .. tostring(S.anchorShift)
            .. " blocks0=" .. (S.anchorBlock0 ~= nil and string.format("0x%X", tonumber(S.anchorBlock0)) or "nil")
    end
    if S.anchorDecode ~= nil then
        for _, l in ipairs(S.anchorDecode) do
            lines[#lines + 1] = l
        end
    end
    if S.lastDump ~= nil then
        local d = S.lastDump
        lines[#lines + 1] = "pool_dump bp=" .. string.format("0x%X", d.bp)
            .. " walked=" .. tostring(d.n) .. " valid=" .. tostring(d.valid)
            .. " known=" .. tostring(d.known) .. " (see usmap_block.txt / usmap_names.txt)"
    end
    if S.dumpErr ~= nil then
        lines[#lines + 1] = "pool_dump_err " .. tostring(S.dumpErr)
    end
    if S.gLayout ~= nil then
        local g = S.gLayout
        lines[#lines + 1] = "gLayout gnames=" .. tostring(g.gnames)
            .. " Name_Blocks=" .. string.format("0x%X", g.Name_Blocks)
            .. " Stride=" .. tostring(g.Name_Stride)
            .. " HdrShift=" .. tostring(g.Name_HdrShift)
            .. " BlockBits=" .. tostring(g.Name_BlockBits)
            .. " seeds_ok=" .. tostring(g.validated)
            .. " via_entry=" .. tostring(g.via_entry)
    end
    lines[#lines + 1] = "gnames=" .. (S.gnames ~= nil and string.format("0x%X", tonumber(S.gnames)) or "nil")
        .. " blocks_off=" .. string.format("0x%X", off.Name_Blocks)
    lines[#lines + 1] = "obj_find step=" .. tostring(S.oaStep)
        .. " anchor_obj=" .. (S.anchorObjAddr ~= nil and string.format("0x%X", S.anchorObjAddr) or "nil")
        .. " scan_regions=" .. tostring(S.scanRegions and #S.scanRegions or 0)
        .. " (img=" .. tostring(S.imgRegions and #S.imgRegions or 0)
        .. " priv=" .. tostring(S.privRegions and #S.privRegions or 0)
        .. " map=" .. tostring(S.mappedRegions and #S.mappedRegions or 0) .. ")"
        .. " exe_base=" .. (S.exeBase ~= nil and string.format("0x%X", S.exeBase) or "nil")
        .. " candidates=" .. tostring(S.oScanned or 0)
        .. " scan_ri=" .. tostring(S.oRi) .. " scan_pos=" .. tostring(S.oPos)
        .. " miss=" .. tostring(S.oaMiss == true)
    if S.objArray ~= nil then
        local a = S.objArray
        lines[#lines + 1] = "objarray layout=" .. (a.fixed and "fixed" or "chunked")
            .. " objects=" .. string.format("0x%X", tonumber(a.objects))
            .. " items=" .. string.format("0x%X", tonumber(a.items))
            .. " struct=" .. string.format("0x%X", tonumber(a.base))
            .. " num=" .. tostring(a.num) .. " item_size=" .. string.format("0x%X", a.itemSize)
            .. " chunks=" .. tostring(a.chunks) .. " confirms=" .. tostring(a.confirms)
    else
        lines[#lines + 1] = "objarray=nil"
    end
    if S.sampled ~= nil then
        lines[#lines + 1] = "sampled objects=" .. tostring(S.sampled.samples)
            .. " structs=" .. tostring(S.sampled.structs)
            .. " (see usmap_arr/objsample/struct/prop.txt)"
    end
    lines[#lines + 1] = "counts structs=" .. tostring(S.structs) .. " enums=" .. tostring(S.enums)
        .. " scanned=" .. tostring(S.objScanned)
    lines[#lines + 1] = ""
    pcall(writeFile, "usmap_probe.txt", table.concat(lines, "\n"))
end

-- Dedicated, immediate calibration dump: the full Obj_Name offset table plus the current offsets
-- and exactly what to put in absoluteru_dev.lua. Written right after calibrateOffsets so the data
-- is in a file in milliseconds -- no dependence on finishing (or even starting) the pool scan.
local function writeCalib()
    local off = S.off
    local lines = {
        "[AbsruUsmapDump] offset calibration",
        "at=" .. stampNow(),
        "mode=" .. (S.scanEnabled and "scan (UsmapScan=true)" or "calibrate-only (set UsmapScan=true to scan)"),
    }
    if S.seeds ~= nil then
        for _, seed in ipairs(S.seeds) do
            lines[#lines + 1] = "  seed " .. tostring(seed.name)
                .. " addr=" .. string.format("0x%X", tonumber(seed.addr) or 0)
        end
    end
    lines[#lines + 1] = "current offsets: Obj_Name=" .. string.format("0x%X", off.Obj_Name)
        .. " Obj_Class=" .. string.format("0x%X", off.Obj_Class)
        .. " Obj_InternalIndex=" .. string.format("0x%X", off.Obj_InternalIndex)
        .. " Name_Blocks=" .. string.format("0x%X", off.Name_Blocks)
        .. " Name_Stride=" .. tostring(off.Name_Stride)
        .. " Name_HdrShift=" .. tostring(off.Name_HdrShift)
        .. " Name_BlockBits=" .. tostring(off.Name_BlockBits)
    if S.offTable ~= nil then
        for _, l in ipairs(S.offTable) do
            lines[#lines + 1] = l
        end
    end
    lines[#lines + 1] = "next: pick the NAME? row as Obj_Name, then in absoluteru_dev.lua set"
    lines[#lines + 1] = "  UsmapOffsets = { Obj_Name = 0x.., Name_Stride = 2, Name_HdrShift = 6, Name_BlockBits = 16 }"
    lines[#lines + 1] = "  UsmapScan = true   -- (optional) UsmapScanPrivate = true to also scan heap for the pool"
    lines[#lines + 1] = ""
    pcall(writeFile, "usmap_calib.txt", table.concat(lines, "\n"))
end

local function writeProgress(status)
    local content = table.concat({
        "[AbsruUsmapDump] progress",
        "version=" .. tostring(S.version),
        "phase=" .. tostring(S.phase) .. " status=" .. tostring(status),
        "objects scanned=" .. tostring(S.objScanned)
            .. " / " .. tostring(S.objArray and S.objArray.num or "?"),
        "collected structs=" .. tostring(S.structs) .. " enums=" .. tostring(S.enums),
        "updated=" .. stampNow(),
        "",
    }, "\n")
    pcall(writeFile, "usmap_progress.txt", content)
    S.lastProgMs = nowMs()
end

-- Rate-limited progress write: at most once per PROGRESS_MS, so page-scan quanta (which fire
-- roughly every frame) never turn into a file write every frame.
local function maybeProgress(status)
    if (nowMs() - (S.lastProgMs or 0)) > K.PROGRESS_MS then
        writeProgress(status)
    end
end

-- STEP2: usmap builder --------------------------------------------------------
-- Offsets LOCKED from the real-UObject calibration (usmap_struct.txt / usmap_prop.txt):
--   UStruct:  SuperStruct +0x40, ChildProperties(FField*) +0x50
--   FField:   ClassPrivate(FFieldClass*) +0x08, Next +0x18, NamePrivate +0x20, ArrayDim(i32) +0x30
--   Name of a UObject / UScriptStruct / UEnum / FFieldClass = FName at obj+0x18 (S.off.Obj_Name)
-- Inner-type pointers (FStructProperty.Struct, FArrayProperty.Inner, FEnumProperty.Enum/UnderlyingProp,
-- FMapProperty.Key/Value, FByteProperty.Enum) are NOT calibrated to a fixed slot, so they are
-- AUTO-DISCOVERED: scan the property node tail [0x40..0xA0] for a pointer whose target is, by
-- objClassName, a UScriptStruct / a UEnum, or (for container inners) another FField whose FFieldClass
-- name is a known property type. This is order-independent and self-validating.
local BUILD_CLASSES = {
    "/Script/Engine.SkeletalMesh", "/Script/Engine.Skeleton",
    "/Script/Engine.SkeletalMeshComponent", "/Script/Engine.SkinnedMeshComponent",
    "/Script/Engine.StaticMesh", "/Script/Engine.StaticMeshComponent",
    "/Script/Engine.PhysicsAsset", "/Script/Engine.BodySetup",
    "/Script/Engine.Material", "/Script/Engine.MaterialInstanceConstant",
    "/Script/Engine.MaterialInstance", "/Script/Engine.MaterialInterface",
    "/Script/Engine.MaterialInstanceDynamic",
    "/Script/Engine.Texture2D", "/Script/Engine.Texture",
    "/Script/Engine.AnimSequence", "/Script/Engine.AnimSequenceBase",
    "/Script/Engine.MorphTarget",
}
local B_SUPER, B_CHILDPROPS = 0x40, 0x50
local B_FFCLASS, B_FFNEXT, B_FFNAME, B_ARRAYDIM = 0x08, 0x18, 0x20, 0x30

-- Resumable BFS over struct/enum ADDRESSES rooted at BUILD_CLASSES. State lives in S so a frame-budget
-- yield ("more") resumes cleanly next tick. On "done" S.structList/S.enumList feed serialize() in finish().
local function buildStep()
    local function nameOf(a) return decodeName(a + S.off.Obj_Name) end
    -- FFieldClass is NOT a UObject: its FName Name is at +0x00 (UE5), not +0x18. Try candidates and
    -- accept the first decode that is a known property type; cache the winning offset in S.bFFOff.
    local FFNAME_CANDS = { 0x00, 0x08, 0x18, 0x10, 0x20 }
    local function ffClassName(fc)
        fc = tonumber(fc)
        if fc == nil then return nil end
        -- Once the FFieldClass name offset is locked (first real property), check ONLY that offset.
        -- The multi-candidate fallback is a false-positive magnet (a random ptr decodes to some PTYPE
        -- string at one of 5 offsets), which mis-picked container Inner slots; strict lock kills that.
        if S.bFFOff ~= nil then
            local nm = decodeName(fc + S.bFFOff)
            return (nm ~= nil and K.PTYPE[nm] ~= nil) and nm or nil
        end
        for _, o in ipairs(FFNAME_CANDS) do
            local nm = decodeName(fc + o)
            if nm ~= nil and K.PTYPE[nm] ~= nil then
                S.bFFOff = o
                S.bDiag["FFieldClass.Name"] = string.format("name @ +0x%X", o)
                return nm
            end
        end
        return nil
    end
    local function fieldTypeName(node)
        local fc = readPtr(node + B_FFCLASS)
        if fc == nil then return nil end
        -- one-time raw capture of the first FFieldClass, so the offset is recoverable offline if needed
        if S.bFFRaw == nil then
            S.bFFRaw = true
            local parts = { string.format("FFieldClass @ 0x%X (from node 0x%X)", tonumber(fc), tonumber(node)) }
            for o = 0, 0x28, 8 do
                parts[#parts + 1] = string.format("    +%02X comp=%s dec=%s", o,
                    tostring(readU32(tonumber(fc) + o)), tostring(decodeName(tonumber(fc) + o)))
            end
            S.bDiag["_ffclass_raw"] = table.concat(parts, "\n")
        end
        return ffClassName(fc)
    end
    -- Scan a property node's tail for a pointer satisfying pred(target). from lets Map find its 2nd inner.
    local function scanTail(node, pred, from)
        for o = (from or 0x40), 0xA0, 8 do
            local p = readPtr(node + o)
            local pn = p ~= nil and tonumber(p) or nil
            if looksPtr(pn) and regionOf(pn) ~= nil and pred(pn) then return pn, o end
        end
        return nil
    end
    local function isStructTarget(p)
        local cn = objClassName(p)
        return type(cn) == "string" and cn:find("ScriptStruct") ~= nil and nameOf(p) ~= nil
    end
    local function isEnumTarget(p)
        local cn = objClassName(p)
        return cn == "Enum" and nameOf(p) ~= nil
    end
    local function isFieldTarget(p)
        local fc = readPtr(p + B_FFCLASS)
        if fc == nil or regionOf(tonumber(fc)) == nil then return false end
        return ffClassName(fc) ~= nil
    end

    local diag = S.bDiag
    local function note(kind, off)
        if diag[kind] == nil and off ~= nil then
            diag[kind] = string.format("%s inner @ +0x%X", kind, off)
        end
    end

    local function enqueueStruct(addr)
        local a = tonumber(addr)
        if a == nil or S.bSeenS[a] then return end
        if regionOf(a) == nil then return end
        local nm = nameOf(a)
        if nm == nil or #nm == 0 then return end
        S.bSeenS[a] = true
        S.bQueue[#S.bQueue + 1] = a
    end
    -- UEnum::Names is a TArray<TPair<FName,int64>> (stride 0x10, value at +8). Scan the UEnum tail for a
    -- {ptr, count} where TWO consecutive 0x10-stride entries decode -- the pair-decode gate rejects the
    -- FString CppType ptr (whose +0x10 is wide-char garbage) that sits just before Names.
    local function enumEntriesAuto(enumAddr)
        for o = 0x28, 0xC0, 8 do
            local p = readPtr(enumAddr + o)
            local pn = p ~= nil and tonumber(p) or nil
            if looksPtr(pn) and regionOf(pn) ~= nil then
                local cnt = readU32(enumAddr + o + 8)
                if cnt ~= nil and cnt >= 1 and cnt <= 4096 then
                    local e0 = decodeName(pn)
                    local e1 = decodeName(pn + 0x10)
                    if e0 ~= nil and #e0 >= 1 and e1 ~= nil and #e1 >= 1 then
                        local entries = {}
                        for i = 0, cnt - 1 do
                            local nm = decodeName(pn + i * 0x10)
                            if nm ~= nil and #nm >= 1 then
                                local val = readI64(pn + i * 0x10 + 8)
                                entries[#entries + 1] = { name = nm:gsub("^.*::", ""), value = val or i }
                            end
                        end
                        if #entries >= math.floor(cnt / 2) and #entries > 0 then return entries, o end
                    end
                end
            end
        end
        return {}, nil
    end
    local function enqueueEnum(addr)
        local a = tonumber(addr)
        if a == nil or S.bSeenE[a] then return end
        if regionOf(a) == nil then return end
        local nm = nameOf(a)
        if nm == nil or #nm == 0 then return end
        S.bSeenE[a] = true
        if S.bEnumRaw == nil then
            S.bEnumRaw = true
            local parts = { string.format("UEnum %s @ 0x%X", nm, a) }
            for o = 0, 0xC0, 8 do
                local p = readPtr(a + o)
                local pn = p ~= nil and tonumber(p) or nil
                parts[#parts + 1] = string.format("    +%02X val=0x%X reg=%s cnt@+8=%s dec=%s dec+10=%s",
                    o, pn or 0, tostring(pn and regionOf(pn) or "-"), tostring(readU32(a + o + 8)),
                    tostring(pn and looksPtr(pn) and decodeName(pn) or nil),
                    tostring(pn and looksPtr(pn) and decodeName(pn + 0x10) or nil))
            end
            S.bDiag["_enum_raw"] = table.concat(parts, "\n")
        end
        local okE, entries, off = pcall(enumEntriesAuto, a)
        note("Enum.Names", off)
        S.enumList[#S.enumList + 1] = { name = nm, entries = okE and entries or {} }
    end

    -- sizeof(FProperty): confirmed 0x70 (StructProperty.Struct, a reliably-typed UScriptStruct* match,
    -- sits there). Inner/Key/Value/UnderlyingProp of containers are the first post-base members, so the
    -- field-inner scans START at 0x70 -- scanning from 0x40 mis-picked a spurious FField-looking ptr @0x48.
    local FPROP_BASE = 0x70
    local function buildSpec(node, tname, depth)
        local spec = { t = tname }
        if depth > 8 then return spec end
        if tname == "StructProperty" then
            local sp, o = scanTail(node, isStructTarget)
            if sp then spec.struct = nameOf(sp); note("StructProperty.Struct", o); enqueueStruct(sp) end
        elseif tname == "EnumProperty" then
            local ep, oe = scanTail(node, isEnumTarget)
            if ep then spec.enum = nameOf(ep); note("EnumProperty.Enum", oe); enqueueEnum(ep) end
            local ip = scanTail(node, isFieldTarget, FPROP_BASE)
            spec.inner = ip and buildSpec(ip, fieldTypeName(ip), depth + 1) or { t = "ByteProperty" }
        elseif tname == "ByteProperty" then
            local ep, oe = scanTail(node, isEnumTarget)
            if ep then spec.enum = nameOf(ep); note("ByteProperty.Enum", oe); enqueueEnum(ep) end
        elseif tname == "ArrayProperty" or tname == "SetProperty" or tname == "OptionalProperty" then
            local ip, o = scanTail(node, isFieldTarget, FPROP_BASE)
            note(tname .. ".Inner", o)
            spec.inner = ip and buildSpec(ip, fieldTypeName(ip), depth + 1) or { t = "StructProperty" }
        elseif tname == "MapProperty" then
            local ip1, o1 = scanTail(node, isFieldTarget, FPROP_BASE)
            local ip2 = o1 and scanTail(node, isFieldTarget, o1 + 8) or nil
            note("MapProperty.KV", o1)
            spec.inner = ip1 and buildSpec(ip1, fieldTypeName(ip1), depth + 1) or { t = "IntProperty" }
            spec.value = ip2 and buildSpec(ip2, fieldTypeName(ip2), depth + 1) or { t = "IntProperty" }
        end
        return spec
    end

    local function processStruct(addr)
        local nm = nameOf(addr)
        if nm == nil or #nm == 0 then return end
        local superName
        local sp = readPtr(addr + B_SUPER)
        local spn = sp ~= nil and tonumber(sp) or nil
        if looksPtr(spn) and regionOf(spn) ~= nil then
            local snm = nameOf(spn)
            if snm ~= nil and #snm > 0 then superName = snm; enqueueStruct(spn) end
        end
        local props = {}
        local node = readPtr(addr + B_CHILDPROPS)
        local nn = node ~= nil and tonumber(node) or nil
        local guard = 0
        while looksPtr(nn) and regionOf(nn) ~= nil and guard < 4000 do
            guard = guard + 1
            local tname = fieldTypeName(nn)
            if tname ~= nil and K.PTYPE[tname] ~= nil then
                local pname = decodeName(nn + B_FFNAME)
                local adim = readU32(nn + B_ARRAYDIM)
                if adim == nil or adim < 1 or adim > 4096 then adim = 1 end
                if pname ~= nil and #pname > 0 then
                    local okS, spec = pcall(buildSpec, nn, tname, 0)
                    props[#props + 1] = { name = pname, arrayDim = adim,
                        type = (okS and spec) or { t = tname } }
                end
            end
            local nxt = readPtr(nn + B_FFNEXT)
            nn = nxt ~= nil and tonumber(nxt) or nil
        end
        S.structList[#S.structList + 1] = { name = nm, super = superName, props = props }
    end

    -- One-time init: resolve roots to real UStruct addresses and seed the queue.
    if not S.buildInit then
        S.buildInit = true
        S.structList, S.enumList = {}, {}
        S.bSeenS, S.bSeenE = {}, {}
        S.bQueue, S.bQi = {}, 1
        S.bDiag = {}
        diag = S.bDiag
        local lc = findSluaFn("loadClass")
        if type(lc) ~= "function" then
            writeError("build", "loadClass not found -- cannot seed roots")
            return "done"
        end
        local seeded, failed = {}, {}
        for _, path in ipairs(BUILD_CLASSES) do
            local ok, cls = pcall(lc, path)
            if ok and cls ~= nil then
                local wa = rawAddr(cls)
                if wa ~= nil then
                    local real = realFromWrapper(tonumber(wa))
                    if real ~= nil and regionOf(real) ~= nil and decodeName(real + S.off.Obj_Name) ~= nil then
                        enqueueStruct(real)
                        seeded[#seeded + 1] = path
                    else
                        failed[#failed + 1] = path .. "(real?)"
                    end
                else
                    failed[#failed + 1] = path .. "(wrap?)"
                end
            else
                failed[#failed + 1] = path .. "(load?)"
            end
        end
        S.bSeeded, S.bFailed = seeded, failed
        if #S.bQueue == 0 then
            writeError("build", "no root classes resolved: " .. table.concat(failed, ", "))
            return "done"
        end
    end

    local deadline = nowMs() + (S.scanBudgetMs or 10)
    local processed = 0
    while S.bQi <= #S.bQueue do
        local addr = S.bQueue[S.bQi]
        S.bQi = S.bQi + 1
        pcall(processStruct, addr)
        processed = processed + 1
        if #S.structList >= 20000 then break end
        if (processed % 4) == 0 and nowMs() >= deadline then break end
    end
    if S.bQi > #S.bQueue or #S.structList >= 20000 then return "done" end
    return "more"
end

local function writeBuildDiag()
    local d = S.bDiag or {}
    local lines = {
        "[AbsruUsmapDump] STEP2 usmap build @ " .. stampNow(),
        "structs=" .. tostring(#(S.structList or {})) .. " enums=" .. tostring(#(S.enumList or {})),
        "roots seeded=" .. tostring(S.bSeeded and #S.bSeeded or 0)
            .. " failed=" .. tostring(S.bFailed and #S.bFailed or 0),
    }
    if S.bFailed and #S.bFailed > 0 then
        lines[#lines + 1] = "  failed: " .. table.concat(S.bFailed, ", ")
    end
    lines[#lines + 1] = "discovered offsets:"
    for _, k in ipairs({ "FFieldClass.Name", "StructProperty.Struct", "ArrayProperty.Inner",
        "SetProperty.Inner", "OptionalProperty.Inner", "MapProperty.KV", "EnumProperty.Enum",
        "ByteProperty.Enum", "Enum.Names" }) do
        lines[#lines + 1] = "  " .. k .. ": " .. (d[k] or "not seen")
    end
    if d["_ffclass_raw"] ~= nil then
        lines[#lines + 1] = "first FFieldClass raw:"
        lines[#lines + 1] = d["_ffclass_raw"]
    end
    if d["_enum_raw"] ~= nil then
        lines[#lines + 1] = "first UEnum raw:"
        lines[#lines + 1] = d["_enum_raw"]
    end
    lines[#lines + 1] = "first structs:"
    for i = 1, math.min(60, #(S.structList or {})) do
        local st = S.structList[i]
        lines[#lines + 1] = string.format("  %-40s super=%-28s props=%d",
            tostring(st.name), tostring(st.super), #(st.props or {}))
    end
    lines[#lines + 1] = "enums:"
    for i = 1, math.min(40, #(S.enumList or {})) do
        local e = S.enumList[i]
        lines[#lines + 1] = string.format("  %-40s entries=%d", tostring(e.name), #(e.entries or {}))
    end
    lines[#lines + 1] = ""
    pcall(writeFile, "usmap_build.txt", table.concat(lines, "\n"))
end

local function finish()
    local okEnc, bytes, nameCount = pcall(serialize, S.enumList, S.structList)
    if not okEnc then
        writeError("serialize", bytes)
        return
    end
    pcall(writeFile, "C7.usmap.hex", toHex(bytes) .. "\n")
    pcall(writeFile, "C7.usmap", bytes)
    pcall(writeFile, "usmap_done.txt", table.concat({
        "[AbsruUsmapDump] usmap written",
        "bytes=" .. tostring(#bytes),
        "names=" .. tostring(nameCount) .. " enums=" .. tostring(#S.enumList)
            .. " structs=" .. tostring(#S.structList),
        "version=" .. tostring(K.USMAP_VERSION) .. " (ExplicitEnumValues, compression None)",
        "note=if C7.usmap is truncated by the game file API, rebuild it from C7.usmap.hex offline",
        "done_at=" .. stampNow(),
        "",
    }, "\n"))
    S.phase = "done"
    writeProbe()
    writeProgress("done")
end

-- FFI + region setup -----------------------------------------------------------

local function enumScanRegions(ffi, k32)
    local bit = require("bit")
    local band = bit.band
    local mbi = ffi.new("AbsruUDMBI")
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
            -- GUObjectArray and its FUObjectItem chunks live on the HEAP (MEM_PRIVATE RW), and the
            -- UObjects they point at too -- not in the exe image. So collect every writable committed
            -- region: IMAGE (.data globals / pool), PRIVATE (heap) and MAPPED (shared/section heaps).
            if readable and writable and region >= 16 then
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
        } AbsruUDMBI;
        size_t VirtualQuery(const void* addr, AbsruUDMBI* buf, size_t len);
        void* GetCurrentProcess(void);
        void* GetModuleHandleW(const wchar_t* name);
        int ReadProcessMemory(void* proc, const void* base, void* buf, size_t size, size_t* read);
    ]])

    local okK32, k32 = pcall(ffi.load, "kernel32")
    if not okK32 or k32 == nil then
        k32 = ffi.C
    end
    S.rpm = k32.ReadProcessMemory
    local okProc, proc = pcall(k32.GetCurrentProcess)
    S.proc = okProc and proc or ffi.cast("void*", -1)
    local okExe, exe = pcall(function() return k32.GetModuleHandleW(nil) end) -- exe image base
    S.exeBase = (okExe and exe ~= nil) and tonumber(ffi.cast("uintptr_t", exe)) or nil
    S.bufCap = 16 * K.PAGE
    S.buf = ffi.new("uint8_t[?]", S.bufCap)
    S.readN = ffi.new("size_t[1]")
    -- Separate buffer for page-scanning, so a scan read never clobbers a decode read.
    S.scanCap = K.SCAN_CHUNK
    S.scanBuf = ffi.new("uint8_t[?]", S.scanCap)
    S.blkBuf = ffi.new("uint8_t[?]", S.scanCap) -- inner block scan (findAddrInBlock), separate from scanBuf
    S.scanBudgetMs = math.min(tonumber(S.budgetMs) or 10, K.SCAN_BUDGET_MS)

    -- Offsets: start from K.OFF, overlay UsmapOffsets from absoluteru_dev.lua.
    S.off = {}
    for key, value in pairs(K.OFF) do
        S.off[key] = value
    end
    if type(S.offOverride) == "table" then
        for key, value in pairs(S.offOverride) do
            if type(value) == "number" then
                S.off[key] = value
            end
        end
    end

    local okReg, image, private, mapped = pcall(enumScanRegions, ffi, k32)
    if not okReg or type(image) ~= "table" then
        return false, "regions: " .. tostring(image)
    end
    S.imgRegions, S.privRegions, S.mappedRegions = image, private, mapped or {}
    local combined = {}
    for _, list in ipairs({ image, private, S.mappedRegions }) do
        for _, entry in ipairs(list) do
            combined[#combined + 1] = entry
        end
    end
    S.scanRegions = combined
    if #combined == 0 then
        return false, "no committed readable+writable regions"
    end
    S.seeds = gatherSeeds()
    S.nameHits, S.seenHit = {}, {}
    S.nRi, S.nPos = 1, 0
    S.pRi, S.pPos = 1, 0
    S.oRi, S.oPos = 1, 0
    S.seenStruct, S.seenEnum = {}, {}
    S.structList, S.enumList = {}, {}
    S.setupDone = true
    return true
end

-- Timer / arming (same channel as AbsruModelProbe / AbsruKeyRead) ---------------

local function worldUp()
    local me = nil
    pcall(function() me = Game and Game.me end)
    if me ~= nil then
        return true
    end
    -- A live UI world is enough to have a populated class registry.
    local mgr = nil
    pcall(function() mgr = Game and Game.NewUIManager end)
    return mgr ~= nil and importSafe("Actor") ~= nil
end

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

local function tick()
    if S.done or S.disabled then
        return
    end
    if S.phase == "wait" then
        if not worldUp() then
            S.waitTries = S.waitTries + 1
            if S.waitTries >= K.WAIT_TRIES then
                writeError("wait", "no live world after " .. tostring(S.waitTries) .. " tries")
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
        writeProbe()
        if #S.seeds < 2 then
            writeError("seeds", "fewer than 2 slua anchor objects resolved (need raw addresses)")
            return
        end
        S.phase = "calib"
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "calib" then
        -- Pure fixed-address reads on the anchors (milliseconds, no memory scan). Write the offset
        -- table immediately, then STOP unless UsmapScan is set -- so the first run is a ~5 s probe,
        -- not a multi-minute pool scan, and the calibration data always lands in a file.
        pcall(calibrateOffsets)
        writeProbe()
        pcall(writeCalib)
        pcall(probeSlua)   -- PRIORITY PATH: slua reflection (tiny, no memory scan) -> usmap_slua.txt
        pcall(probeDumpApi) -- STEP1c: slua dumpUObjects()/loadClass() probe -> usmap_dump.txt
        if not S.scanEnabled then
            writeProgress("calibrated + slua probed (UsmapScan not set -> stopped; see usmap_slua.txt, usmap_dump.txt)")
            S.done = true
            return
        end
        S.phase = "gnames"
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "gnames" then
        local r = scanGNames()
        if r == "found" then
            S.phase = S.buildEnabled and "build" or "structcalib"
            writeProbe()
        elseif r == "more" then
            maybeProgress("gnames " .. tostring(S.gstep)
                .. " hits=" .. tostring(S.nameHits and #S.nameHits or 0))
        else
            writeProbe()
            writeError("gnames", "FNamePool not located: name_hits="
                .. tostring(S.nameHits and #S.nameHits or 0) .. " gstep=" .. tostring(S.gstep))
            return
        end
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "structcalib" then
        -- Pivot (fix #17): GUObjectArray entries are obfuscated (ACE) -> 0 raw-pointer hits. Skip it
        -- and calibrate the UStruct/FField/UEnum layout directly from live plaintext type pointers.
        -- One bounded pass (fixed reads + shallow pointer-follow), dump, then stop.
        pcall(calibrateStructs)
        writeProbe()
        writeProgress("struct calibration dumped (usmap_struct.txt / usmap_prop.txt), stopped")
        S.done = true
        return
    end
    if S.phase == "build" then
        local r = buildStep()
        maybeProgress("building structs=" .. tostring(#(S.structList or {}))
            .. " enums=" .. tostring(#(S.enumList or {})) .. " queue=" .. tostring(#(S.bQueue or {})))
        if r == "done" then
            pcall(writeBuildDiag)
            finish()
            S.done = true
        else
            schedule(K.STEP_SEC, tick)
        end
        return
    end
    if S.phase == "walk" then
        local r = walkQuantum()
        maybeProgress("walking")
        if r == "done" then
            finish()
            S.done = true
        else
            schedule(K.STEP_SEC, tick)
        end
        return
    end
end

local function arm(by, quiet)
    if S.armed or S.disabled or S.done then
        return S.armed
    end
    if not schedule(K.FIRST_DELAY, tick, quiet) then
        return false
    end
    S.armed = true
    pcall(writeFile, "usmap_start.txt", table.concat({
        "[AbsruUsmapDump] armed",
        "version=" .. tostring(S.version),
        "armed_by=" .. tostring(by),
        "dir=" .. tostring(S.dir),
        "at=" .. stampNow(),
        "",
    }, "\n"))
    return true
end

-- Offline self-test of the whole GNames + GUObjectArray calibration pipeline (not used
-- in-game; run from the LuaJIT smoke). It reuses ensureSetup (real ffi + RPM over this
-- process), then builds a synthetic FNamePool, name block, FUObjectItem array and two seed
-- objects IN ffi buffers at their real addresses and runs scanGNames/scanObjArray/decodeName
-- against them. RPM(GetCurrentProcess) reads our own buffers, so the exact in-game read path
-- is exercised; a pass proves the scan logic is correct and an in-game miss is a wrong offset,
-- not a logic bug. Returns a result table (assertions live in the smoke script).
function M._SelfTestScan()
    local ok, err = ensureSetup()
    if not ok then
        return { setupErr = tostring(err) }
    end
    local ffi = S.ffi
    local off = S.off
    S.scanBudgetMs = 1000 -- no frame budget offline; run each sub-step to completion
    local keep = {}
    local function alloc(n)
        local b = ffi.new("uint8_t[?]", n)
        keep[#keep + 1] = b
        return b
    end
    local function A(b) return tonumber(ffi.cast("uintptr_t", b)) end
    local function wptr(b, o, val)
        ffi.cast("uintptr_t*", ffi.cast("uint8_t*", b) + o)[0] = ffi.cast("uintptr_t", val)
    end
    local function wu32(b, o, val) ffi.cast("uint32_t*", ffi.cast("uint8_t*", b) + o)[0] = val end
    local function wu16(b, o, val) ffi.cast("uint16_t*", ffi.cast("uint8_t*", b) + o)[0] = val end
    local function wstr(b, o, s)
        for i = 1, #s do (ffi.cast("uint8_t*", b) + o + i - 1)[0] = s:byte(i) end
    end

    -- Name block: a CONTIGUOUS run of FNameEntry records (u16 header = Len<<6, bIsWide=0, then the
    -- ANSI name, advanced to the next record aligned up to stride 2) -- so the pool locator's forward
    -- block-walk reads them all and the >=20-valid-name confirm path is exercised, not just a stub.
    local NB = alloc(1024)
    local within = {}
    local p = 0
    local function put(s)
        wu16(NB, p, #s * 64); wstr(NB, p + 2, s)
        within[s] = p / 2 -- comparison index = byte offset / stride
        p = p + 2 + #s
        p = p + (p % 2) -- align up to stride 2
    end
    put("None"); put("Object"); put("Actor"); put("Class")
    put("Vector"); put("X"); put("Y"); put("Z") -- STEP1b struct + property-chain names
    for i = 0, 17 do put(string.format("Filler%02d", i)) end -- >=20 total valid names
    -- FNamePool: Blocks[0] -> the name block.
    local FP = alloc(0x100)
    wptr(FP, off.Name_Blocks, A(NB))
    -- Seed UObjects: Obj_Name = comparison index (at 0x18), Obj_Class (0x10) a pointer to a UClass --
    -- so liveItemObj() accepts them during the exact-address GUObjectArray scan and their names decode.
    local CLS = alloc(0x40) -- a fake UClass the anchors/fillers point at via Obj_Class
    wu32(CLS, off.Obj_Name, within.Class) -- its name decodes to "Class" so the sampleDump struct path runs
    local SO1 = alloc(0x60); wu32(SO1, off.Obj_Name, within.Object); wptr(SO1, off.Obj_Class, A(CLS))
    local SO2 = alloc(0x60); wu32(SO2, off.Obj_Name, within.Actor); wptr(SO2, off.Obj_Class, A(CLS))
    local SO3 = alloc(0x60); wu32(SO3, off.Obj_Name, within.Class); wptr(SO3, off.Obj_Class, A(CLS))

    S.seeds = {
        { addr = A(SO1), name = "Object" },
        { addr = A(SO2), name = "Actor" },
        { addr = A(SO3), name = "Class" },
    }
    S.privRegions = { { base = A(NB), size = 512 } }
    S.imgRegions = { { base = A(FP), size = 0x100 } }
    S.offCalibrated = nil
    S.gstep, S.anchorComp, S.anchorName = nil, nil, nil
    S.gnames, S.poolInit, S.gLayout, S.lastDump = nil, nil, nil, nil
    S.nameHits, S.seenHit = {}, {}
    S.nRi, S.nPos, S.pRi, S.pPos = 1, 0, 1, 0

    local r, guard = "more", 0
    while r == "more" and guard < 100000 do
        r = scanGNames(); guard = guard + 1
    end
    local gnamesOk = (r == "found" and S.gnames ~= nil)

    -- GUObjectArray located on the HEAP by EXACT anchor ADDRESS (fix #16): a block of FUObjectItem
    -- (stride 0x18) whose Object* fields point at the anchors/fillers, with a zero guard item before
    -- item[0] and after item[11] so the backward base-walk and forward live-count stop at the real
    -- boundaries. The anchor "Object" address lands at item[2]. The scan finds the exact address as an
    -- 8-byte word, confirms the cell via strideAt, and reconstructs base/num -- no struct, no chunk table.
    local ITEM = 0x18
    local OBJF = alloc(0x60); wptr(OBJF, off.Obj_Class, A(CLS)) -- filler live object (name decodes "None")
    local BIG = alloc(0x600)                                   -- [0..0x18) zero guard; items from 0x18
    local arrayBase = A(BIG) + ITEM                            -- item[0] base (guard item sits before it)
    for kk = 0, 11 do
        local obj = (kk == 2 and SO1) or (kk == 5 and SO2) or (kk == 9 and SO3) or OBJF
        wptr(BIG, ITEM + kk * ITEM, A(obj))                    -- anchor Object addr lands at item[2]
    end
    -- item[12] (arrayBase + 12*0x18) stays zero (ffi.new zero-inits) -> forward live-count stops at 12.

    S.scanRegions = { { base = A(BIG), size = 0x600, cls = "PRIVATE" } }
    S.oaStep, S.objArray, S.oaMiss, S.anchorObjAddr = nil, nil, nil, nil
    S.oRi, S.oPos, S.oSlot = 1, 0, 0
    local rr, g2 = "more", 0
    while rr == "more" and g2 < 100000 do
        rr = scanObjArray(); g2 = g2 + 1
    end
    local objOk = rr == "found" and S.objArray ~= nil
    local arr = S.objArray

    -- fix #12: exercise the one-pass raw dump (writes are no-ops offline; S.sampled is populated).
    if objOk then pcall(sampleDump) end

    -- fix #17 / STEP1b: exercise the validated struct resolver + the FField-chain follow. Build a
    -- synthetic "Vector" UScriptStruct (+0x18 decodes "Vector") whose ChildProperties (at +0x50) heads
    -- an FProperty Next-chain PX -> PY -> PZ (each +0x18 decodes X/Y/Z). A test hook injects it as the
    -- validated anchor; the region set covers the chain so regionOf/followCalibNode decode X,Y,Z.
    local VEC = alloc(0x90); wu32(VEC, off.Obj_Name, within.Vector)
    local PX = alloc(0x40); wu32(PX, off.Obj_Name, within.X)
    local PY = alloc(0x40); wu32(PY, off.Obj_Name, within.Y)
    local PZ = alloc(0x40); wu32(PZ, off.Obj_Name, within.Z)
    wptr(PX, 0, A(PY)); wptr(PY, 0, A(PZ))   -- Next chain at +0x00
    wptr(VEC, 0x50, A(PX))                    -- ChildProperties head at +0x50
    S.regIdx = nil
    S.scanRegions = {
        { base = A(VEC), size = 0x90, cls = "PRIVATE" }, { base = A(PX), size = 0x40, cls = "PRIVATE" },
        { base = A(PY), size = 0x40, cls = "PRIVATE" }, { base = A(PZ), size = 0x40, cls = "PRIVATE" },
    }
    -- STEP1e: the resolver injects the REAL object directly (VEC is already the real UScriptStruct here,
    -- no wrapper box); returns realAddr, label, accepted, wrapperAddr(=real for the test), decoded.
    S.calibResolver = function(name)
        if name == "Vector" then
            local dec = decodeName(A(VEC) + off.Obj_Name)
            return A(VEC), dec, true, A(VEC), dec
        end
        return nil, nil, false, nil, nil
    end
    local calibOk = pcall(calibrateStructs)
    S.calibResolver = nil

    -- slua probes: offline there is no slua, so they just must not throw (import/API -> nil path).
    local sluaOk = pcall(probeSlua)
    local dumpApiOk = pcall(probeDumpApi)

    local decoded = decodeName(A(SO1) + off.Obj_Name)
    return {
        sampled = S.sampled,
        gnamesOk = gnamesOk, gLayout = S.gLayout,
        objOk = objOk, objNum = arr and arr.num,
        itemSize = arr and arr.itemSize,
        objConfirms = arr and arr.confirms,
        objChunks = arr and arr.chunks,
        objFixed = arr and arr.fixed,
        objIdx0 = arr and arr.idx0,
        objBase = arr and arr.items and (arr.items == arrayBase),
        calibOk = calibOk, calib = S.calib, sluaOk = sluaOk, dumpApiOk = dumpApiOk,
        decoded = decoded,
        anchorStride = S.anchorStride, anchorShift = S.anchorShift,
        anchorDecode = S.anchorDecode, lastDump = S.lastDump, dumpErr = S.dumpErr,
        objNameOff = S.off.Obj_Name, offTable = S.offTable, _keep = keep,
    }
end

function M.Start(loader, runtimeFixes, version, diag)
    if S.started then
        return not S.disabled
    end
    S.started = true
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.UsmapDump then
        S.disabled = true
        return false
    end
    S.version = tostring(version)
    S.budgetMs = math.max(2, tonumber(df.UsmapBudgetMs) or 10)
    S.offOverride = type(df.UsmapOffsets) == "table" and df.UsmapOffsets or nil
    S.scanEnabled = df.UsmapScan == true          -- off => fast calibrate-only run (prints table, stops)
    S.scanPrivatePool = df.UsmapScanPrivate == true  -- on => also scan heap for the pool (slow fallback)
    S.sampleMode = df.UsmapSample == true          -- on => after objarray, dump raw layout material & stop
    S.buildEnabled = df.UsmapBuild == true          -- STEP2: after gnames, BFS the type graph -> C7.usmap

    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/usmap/"
        end
    end
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        S.disabled = true
        return false
    end
    pcall(writeFile, "usmap_load.txt", "[AbsruUsmapDump] load budget_ms=" .. tostring(S.budgetMs)
        .. " dir=" .. tostring(S.dir) .. " at=" .. stampNow() .. "\n")

    -- No frame timer exists at load; arm("start") tries anyway, OnPanelOpen arms later.
    pcall(arm, "start", true)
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
