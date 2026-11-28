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
    CHECK_EVERY = 256,        -- objects between wall-clock checks inside a quantum
    PAGE = 4096,
    SCAN_MS = 400,            -- wall budget for one GNames/GUObjectArray scan quantum
    USMAP_VERSION = 4,        -- EUsmapVersion.ExplicitEnumValues (CUE4Parse Latest = 5)
    NAME_MAX = 1024,          -- sanity cap on a decoded FName length
    OBJ_MAX = 4000000,        -- sanity cap on GUObjectArray NumElements
    CHUNK_ELEMS = 65536,      -- FChunkedFixedUObjectArray elements per chunk
    PROP_DEPTH = 8,           -- max recursion for nested property types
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
    local header = u16(0x30C4) .. u8(K.USMAP_VERSION) .. u8(0)  -- magic, version, HasVersioning=false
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

-- Extract a pointer from slua text. This build's __tostring prints "<Type>: <16 hex>"
-- with NO 0x prefix (e.g. "UClass: 00000000275D13D8"), so match the hex after the colon;
-- the explicit-0x form is kept as a fallback for other builds.
local function parseHex(text)
    if type(text) ~= "string" then
        return nil
    end
    local hex = text:match("0[xX](%x+)")
    if hex ~= nil and #hex >= 6 then
        local v = castHex(hex)
        if v ~= nil then
            return v
        end
    end
    hex = text:match(":%s*(%x+)")
    if hex ~= nil and #hex >= 8 and #hex <= 16 then
        return castHex(hex)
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

-- Scan readable image/private regions for the FNamePool: for each 8-aligned candidate,
-- try to decode the first seed's FName and require it to equal the known name, then confirm
-- with a second seed. One quantum is wall-clock bounded; returns "found"/"more"/"none".
local function scanGNames()
    local seeds = S.seeds
    if #seeds < 2 then
        return "none"
    end
    -- Read each seed's ComparisonIndex once (from its UObject.Name FName).
    for _, seed in ipairs(seeds) do
        if seed.comp == nil then
            seed.comp = readU32(seed.addr + S.off.Obj_Name)
        end
    end
    if seeds[1].comp == nil or seeds[2].comp == nil then
        return "none"
    end
    local off = S.off
    local regions = S.scanRegions
    local deadline = nowMs() + K.SCAN_MS
    local ri, pos = S.scanRi, S.scanPos
    local function tryCandidate(cand)
        for _, bo in ipairs({ off.Name_Blocks, 0x00, 0x08, 0x10, 0x30, 0x38 }) do
            local saved = off.Name_Blocks
            off.Name_Blocks = bo
            S.gnames = cand
            local d1 = decodeName(seeds[1].addr + off.Obj_Name)
            if d1 == seeds[1].name then
                local d2 = decodeName(seeds[2].addr + off.Obj_Name)
                if d2 == seeds[2].name then
                    return true
                end
            end
            off.Name_Blocks = saved
            S.gnames = nil
        end
        return false
    end
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos + 8 <= size do
            if tryCandidate(base + pos) then
                S.scanRi, S.scanPos = ri, pos
                return "found"
            end
            pos = pos + 8
            if (pos % 8192) == 0 and nowMs() >= deadline then
                S.scanRi, S.scanPos = ri, pos
                return "more"
            end
        end
        ri = ri + 1
        pos = 0
    end
    S.scanRi, S.scanPos = ri, pos
    return "none"
end

-- Scan for GUObjectArray (FChunkedFixedUObjectArray): a candidate whose chunk table yields
-- our first seed object at its InternalIndex, with a plausible NumElements. One quantum.
local function scanObjArray()
    local seed = S.seeds[1]
    local idx = readU32(seed.addr + S.off.Obj_InternalIndex)
    if idx == nil then
        return "none"
    end
    local chunk = floor(idx / K.CHUNK_ELEMS)
    local within = idx % K.CHUNK_ELEMS
    local regions = S.scanRegions
    local deadline = nowMs() + K.SCAN_MS
    local ri, pos = S.objRi, S.objPos
    local function matches(cand)
        -- FChunkedFixedUObjectArray: { FUObjectItem** Objects; FUObjectItem* PreAllocated;
        --   int32 Max; int32 Num; ... }. Objects[chunk] -> FUObjectItem[]; item.Object at +0.
        local objectsPtr = readPtr(cand)
        if objectsPtr == nil then
            return nil
        end
        local num = readU32(cand + 0x14) or readU32(cand + 0x0C)
        if num == nil or num < idx or num > K.OBJ_MAX then
            return nil
        end
        local chunkPtr = readPtr(objectsPtr + chunk * 8)
        if chunkPtr == nil then
            return nil
        end
        for _, itemSize in ipairs({ 24, 16, 32 }) do
            local objPtr = readPtr(chunkPtr + within * itemSize)
            if objPtr == seed.addr then
                return { base = cand, objects = objectsPtr, num = num, itemSize = itemSize }
            end
        end
        return nil
    end
    while ri <= #regions do
        local region = regions[ri]
        local base, size = region.base, region.size
        while pos + 8 <= size do
            local hit = matches(base + pos)
            if hit ~= nil then
                S.objArray = hit
                S.objRi, S.objPos = ri, pos
                return "found"
            end
            pos = pos + 8
            if (pos % 8192) == 0 and nowMs() >= deadline then
                S.objRi, S.objPos = ri, pos
                return "more"
            end
        end
        ri = ri + 1
        pos = 0
    end
    S.objRi, S.objPos = ri, pos
    return "none"
end

local function objectAt(index)
    local arr = S.objArray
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
    local deadline = nowMs() + S.budgetMs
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
    lines[#lines + 1] = "gnames=" .. (S.gnames ~= nil and string.format("0x%X", tonumber(S.gnames)) or "nil")
        .. " blocks_off=" .. string.format("0x%X", off.Name_Blocks)
    if S.objArray ~= nil then
        lines[#lines + 1] = "objarray=" .. string.format("0x%X", tonumber(S.objArray.base))
            .. " num=" .. tostring(S.objArray.num) .. " item_size=" .. tostring(S.objArray.itemSize)
    else
        lines[#lines + 1] = "objarray=nil"
    end
    lines[#lines + 1] = "counts structs=" .. tostring(S.structs) .. " enums=" .. tostring(S.enums)
        .. " scanned=" .. tostring(S.objScanned)
    lines[#lines + 1] = ""
    pcall(writeFile, "usmap_probe.txt", table.concat(lines, "\n"))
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
    local image, private = {}, {}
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
            if readable and writable and region >= 16 then
                local entry = { base = ffi.cast("uintptr_t", mbi.BaseAddress), size = region }
                if mbi.Type == K.MEM_IMAGE then
                    image[#image + 1] = entry
                elseif mbi.Type == K.MEM_PRIVATE then
                    private[#private + 1] = entry
                end
            end
        end
        local nextAddr = ffi.cast("uintptr_t", mbi.BaseAddress) + mbi.RegionSize
        if nextAddr <= addr then
            break
        end
        addr = nextAddr
    end
    -- GNames/GUObjectArray are globals in the exe image; scan image regions first.
    local ordered = {}
    for _, list in ipairs({ image, private }) do
        for _, entry in ipairs(list) do
            ordered[#ordered + 1] = entry
        end
    end
    return ordered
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

    local okReg, regions = pcall(enumScanRegions, ffi, k32)
    if not okReg or type(regions) ~= "table" or #regions == 0 then
        return false, "regions: " .. tostring(regions)
    end
    S.scanRegions = regions
    S.seeds = gatherSeeds()
    S.scanRi, S.scanPos = 1, 0
    S.objRi, S.objPos = 1, 0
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
        S.phase = "gnames"
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "gnames" then
        local r = scanGNames()
        if r == "found" then
            S.phase = "objarray"
            writeProbe()
        elseif r == "more" then
            writeProgress("scanning GNames")
        else
            writeError("gnames", "FNamePool not located/validated against seed names")
            return
        end
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "objarray" then
        local r = scanObjArray()
        if r == "found" then
            S.phase = "walk"
            writeProbe()
        elseif r == "more" then
            writeProgress("scanning GUObjectArray")
        else
            writeError("objarray", "GUObjectArray not located/validated against seed object")
            return
        end
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "walk" then
        local r = walkQuantum()
        if (nowMs() - (S.lastProgMs or 0)) > K.PROGRESS_MS then
            writeProgress("walking")
        end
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
