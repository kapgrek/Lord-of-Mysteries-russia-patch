-- AbsoluteRU in-game skeletal-mesh RENDER geometry dumper (TASK-059, docs/tasks/TASK-059-mesh-dumper.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua returns
-- Enabled = true and MeshDump = true. Follow-up to the costume pipeline: the 66 costume meshes
-- (SK_*) live only in the IoStore container pakchunk9999 (~35 GB .ucas) whose .utoc NetEase never
-- writes to disk (TASK-058), so OFFLINE extraction is blocked. The earlier GeometryScript path
-- (AbsruModelProbe, TASK-050/051) also fails: CopyMeshFromSkeletalMesh reads the SOURCE mesh
-- (FMeshDescription), which is stripped from a shipping build -> 0 vertices.
--
-- NEW PATH (this module): read the RENDER vertex buffer directly from the live UObject in memory.
-- A cooked USkeletalMesh keeps its render data (FSkeletalMeshRenderData) resident -- it is what the
-- GPU draws -- and skeletal position buffers normally retain a CPU-side copy (FPositionVertexBuffer
-- holds a uint8* Data to NumVertices * FVector3f, Stride 12). We reach it the same way AbsruUsmapDump
-- reached the UObject reflection: slua hands us a live USkeletalMesh (via the player's skeletal mesh
-- components), tostring() exposes its C++ address, and we follow raw heap pointers with ffi + safe
-- reads. The pointer-follow is safe here: NetEase ACE obfuscates GUObjectArray entries (TASK-057),
-- but the plain heap pointers inside a UObject's render data read cleanly (as FProperty did).
--
-- WHAT IT RESOLVES (all by self-validating heuristic scan, no public UE5.7 offsets):
--   USkeletalMesh (anchor, raw addr from slua)
--     -> FSkeletalMeshRenderData*            (a heap pointer in the first ~0x1200 bytes of the mesh;
--                                             accepted only when it leads to sane geometry)
--       -> LODRenderData (TArray{Data,Num,Max}, Num in 1..12) -> element[0] (TIndirectArray => T*)
--         -> FPositionVertexBuffer           (signature: Data(ptr) Data2(ptr) Stride==12 NumVertices)
--           -> NumVertices * FVector3f (12 b) = the render positions.
-- CRITICAL CHECK: whether the render buffer still has a CPU copy. If the Stride==12 header is found
-- but its Data pointer is null/0, the positions are GPU-only (CPU copy stripped) -> reported honestly,
-- meaning only a GPU readback (RenderDoc) could get them. If Data is a live heap pointer and the
-- vertices read back as finite, sane floats (a plausible bounding box), the path works.
--
-- SAFE READS (same discipline as TASK-056/057/058): LuaJIT pcall does NOT catch SEH access
-- violations, so we never dereference an engine pointer directly. Every read copies the bytes
-- through ReadProcessMemory(GetCurrentProcess(), ...), which RETURNS FALSE on an unmapped/reprotected
-- page instead of faulting. A wrong offset therefore yields empty/garbage output (detected offline),
-- never a crash. GetCurrentProcess is the pseudo-handle (-1): entirely in-process, ACE untouched.
--
-- Output goes to <Saved>/Mods/logs/mesh/ via LuaFunctionLibrary.SaveStringContentToFile:
--   <MeshName>.obj        -- primitive OBJ, render positions only (v x y z); imports straight into Blender;
--   <MeshName>.bin        -- the same positions as raw little-endian FVector3f (12 b/vertex);
--   mesh_probe.txt        -- every USkeletalMesh seen this session: anchor addr, the resolved
--                            renderData/lod/positionBuffer pointers, NumVertices, Data/VertexData null
--                            state, Stride, the first vertices and the bounding box (tune here on run 1);
--   mesh_progress.txt     -- running tally "captured N costumes: <names>" (survives re-scans);
--   mesh_done.txt / mesh_error.txt.
--
-- PASSIVE / BACKGROUND (Stage 2): the module is NOT one-shot. After the world is up it walks the
-- player's (and any preview actor's) skeletal mesh components on a timer AND on every panel/wardrobe
-- open, deduplicates by mesh name, and auto-dumps each NEW costume mesh. Already-dumped meshes are
-- skipped in-session (S.seen) and across relaunches (the <MeshName>.obj already exists on disk, checked
-- via BlueprintPathsLibrary.FileExists). The user just plays and flips through the wardrobe; locked
-- costumes are captured too as long as the wardrobe draws their 3D preview (the mesh loads into memory;
-- we dump everything rendered, never filtering by "equipped"). Set MeshOnce = true to stop after one.
--
-- Constraints (as TASK-050/055/056/057/058): the game is never launched or written to by this code,
-- every ffi/engine call is wrapped in pcall, there is a hard per-frame budget, and the module stays
-- silent (nothing touched) unless MeshDump = true.

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local get, importSafe, callMethod = U.get, U.importSafe, U.callMethod
local objectName, className, count, item = U.objectName, U.className, U.count, U.item
local nowMs, stamp, safeName = U.nowMs, U.stamp, U.safeName

local M = {}
local S = {
    started = false, disabled = false, armed = false, setupDone = false, done = false,
    budgetMs = 8, waitTries = 0, phase = "wait", pass = 0, captured = 0,
}

local K = {
    FIRST_DELAY = 3,          -- s before the first arming tick
    WAIT_SEC = 2,             -- player / world poll period
    WAIT_TRIES = 450,         -- ~15 min without a live world -> give up
    STEP_SEC = 0,             -- yield-and-continue between frame quanta
    RESCAN_SEC = 5,           -- idle re-walk period (new costumes shown while playing)
    PROGRESS_MS = 1500,       -- min wall time between mesh_progress.txt rewrites
    PAGE = 4096,
    SCAN_BUDGET_MS = 6,       -- HARD wall budget per quantum
    -- Pointer sanity (plausible user-space heap/image pointer).
    PTR_MIN = 0x10000, PTR_MAX = 0x7FFFFFFFFFFF,
    -- Render-data resolution.
    -- slua box -> real engine object. AbsruUsmapDump STEP1e proved this build's tostring address is a
    -- BOXED WRAPPER, with the real UObject at *(wrapper+0x10). We try 0x10 first, then alternates, and
    -- accept whichever deref self-validates (resolves to real geometry).
    WRAP_OFFS = { 0x10, 0x08, 0x18, 0x28, 0x30 },
    COMP_WINDOW = 0x800,      -- bytes of a real USkeletalMeshComponent scanned for the SkeletalMesh UObject*
    COMP_TRIES = 64,          -- max heap pointers tested while scanning a component for its mesh
    MAX_ADDR_DIAG = 8,        -- live components whose address resolution is logged to mesh_addr.txt
    SMESH_WINDOW = 0x1400,    -- bytes of USkeletalMesh scanned for the FSkeletalMeshRenderData pointer
    RD_WINDOW = 0x48,         -- bytes of FSkeletalMeshRenderData scanned for the LODRenderData TArray
    LOD_WINDOW = 0x980,       -- bytes of FSkeletalMeshLODRenderData scanned for the position-buffer sig
    MAX_LODS = 12,            -- plausible LODRenderData.Num
    POS_STRIDE = 12,          -- FPositionVertexBuffer.Stride for FVector3f positions
    MIN_VERTS = 64,           -- real position buffers are >> this; rejects stub fields (N=12 false hit, BugA)
    MAX_VERTS = 4000000,
    COORD_MAX = 1.0e6,        -- |coord| sanity (Unreal units, cm)
    BBOX_MIN = 0.05,          -- min bounding-box diagonal (cm) to reject a degenerate/zero buffer
    BBOX_MAX = 5.0e5,
    DISTINCT_MIN = 8,         -- distinct sampled vertices required (rejects a repeating garbage pattern)
    MAX_CANDS = 24,           -- Stride==12 candidates recorded per lod0 for calibration
    VERT_SAMPLE = 48,         -- vertices read to validate a candidate buffer
    READ_VERTS = 4096,        -- vertices per RPM while streaming the whole buffer
    -- Round-5 whole-buffer quality gate (the first-48 sample can read clean while the tail is garbage).
    COORD_HARD = 1.0e4,       -- a single vertex with |coord| > this (cm) is an outlier: dropped from .obj
    BAD_RATIO_MAX = 0.01,     -- if > this fraction of the WHOLE buffer is outlier/NaN/Inf => reject it all
    UNIQ_FRAC = 0.05,         -- distinct X must be >= this fraction of N (uniqX=1 repeat => reject)
    UNIQ_MIN = 8,             -- floor on the distinct-X requirement for small buffers
    PARTIAL_MIN_FRAC = 0.98,  -- RPM truncated below this fraction of N => GPU-partial, reject (retry later)
    MAX_QFAIL = 4,            -- re-stream a quality-rejected mesh up to this many passes (page may load)
    MAX_REJECT = 24,          -- cap lines in mesh_rejected.txt
    -- Round-6 index buffer (faces -> solid body). FMultiSizeIndexContainer -> FRawStaticIndexBuffer16or32
    -- { Data(ptr), Num(i32), Max(i32) }. Found by self-validating scan: Num%3==0, in range, all idx < N.
    IDX_MAX_RATIO = 12,       -- index Num may be up to this * NumVertices (triangles reuse verts)
    IDX_OBJ_WINDOW = 0x40,    -- bytes scanned inside a pointed-to index object for its {Data,Num} pair
    IDX_SAMPLE = 96,          -- indices sampled across the buffer to validate (all must be < NumVertices)
    IDX_SPAN_FRAC = 0.5,      -- max sampled index must reach this fraction of N (a real buffer spans verts)
    IDX_MAX_PROBE = 4000,     -- cap {Data,Num} pairs tested while hunting the index buffer (perf guard)
    READ_IDX = 8192,          -- indices per RPM while streaming faces
    MAX_GEOM = 3,             -- meshes whose lod0 geometry-buffer calibration is dumped (mesh_geom_*.txt)
    GEOM_PEEK = 16,           -- bytes peeked at each heap pointer in the calibration dump
    MAX_MESHES = 256,         -- cap on distinct meshes tracked in one session
    MAX_FAIL = 2,             -- re-probe an unresolved mesh at most this many times, then drop it (BugB)
    MAX_PROBE = 80,           -- cap probe lines so the file can't explode (BugB: was 7818 lines)
    MAX_HEX = 6,              -- cap lod0 word-dump files emitted for calibration
    -- Windows memory constants.
    MEM_COMMIT = 0x1000, MEM_PRIVATE = 0x20000, MEM_MAPPED = 0x40000, MEM_IMAGE = 0x1000000,
    PAGE_GUARD = 0x100, READABLE_BITS = 0xEE, WRITABLE_BITS = 0xCC,
}

local floor, format, schar = math.floor, string.format, string.char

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
    pcall(writeFile, "mesh_error.txt",
        "[AbsruMeshDump] error at " .. tostring(where) .. ": " .. tostring(err) .. "\n"
        .. "phase=" .. tostring(S.phase) .. " pass=" .. tostring(S.pass)
        .. " captured=" .. tostring(S.captured) .. " at=" .. stampNow() .. "\n")
end

-- true / false / nil(unknown): does path already exist (cross-session dedup)?
local function fileExists(path)
    local paths = S.paths
    if paths == nil or type(paths.FileExists) ~= "function" then
        return nil
    end
    local ok, result = pcall(paths.FileExists, path)
    if not ok then
        return nil
    end
    return result == true
end

-- FFI safe reads (one-to-one with AbsruUsmapDump / AbsruTocDump) ----------------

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

local function rU32(o) return tonumber(S.ffi.cast("uint32_t*", S.ffi.cast("uint8_t*", S.buf) + o)[0]) end

-- Pointer (uint64) at absolute addr as a Lua number (heap/image pointers fit in a double).
local function readPtrAt(addr)
    if not readMem(addr, 8) then return nil end
    local lo = rU32(0)
    local hi = rU32(4)
    return lo + hi * 4294967296
end

local function readU32At(addr)
    if not readMem(addr, 4) then return nil end
    return rU32(0)
end

local function readU16At(addr)
    if not readMem(addr, 2) then return nil end
    return tonumber(S.ffi.cast("uint16_t*", S.buf)[0])
end

local function ptrOk(p)
    return p ~= nil and p >= K.PTR_MIN and p <= K.PTR_MAX and (p % 4) == 0
end

-- slua address resolution (from AbsruUsmapDump) --------------------------------

local ADDR_METHODS = {
    "GetAddress", "GetAddr", "GetCppPtr", "GetCPPAddress", "GetObjectAddress",
    "GetPtr", "ToPtr", "GetHandle", "GetCPtr", "Address",
}

local function castHex(hex)
    if hex == nil then return nil end
    local ok, value = pcall(function()
        return S.ffi.cast("uintptr_t", S.ffi.cast("void*", tonumber("0x" .. hex)))
    end)
    if ok and value ~= nil then
        local n = tonumber(value)
        if n ~= nil and n ~= 0 then return n end
    end
    return nil
end

-- Binary search the sorted committed-region index for the region containing addr (or nil).
local function regionOf(addr)
    local list = S.allSorted
    if list == nil or addr == nil then return nil end
    local lo, hi = 1, #list
    while lo <= hi do
        local mid = floor((lo + hi) / 2)
        local r = list[mid]
        if addr < r.base then hi = mid - 1
        elseif addr >= r.base + r.size then lo = mid + 1
        else return r end
    end
    return nil
end

-- Region class ("PRIVATE"/"MAPPED"/"IMAGE") of an address, or nil if uncommitted/unreadable.
local function regionClass(addr)
    local r = regionOf(addr)
    return r and r.cls or nil
end

-- Is addr inside committed heap (PRIVATE/MAPPED)? A live UObject instance is heap-allocated, so an
-- address in an IMAGE/module region (the constant 0x7FF4... class/vtable pointer seen in BugB) is NOT
-- an instance address.
local function inHeap(addr)
    local cls = regionClass(addr)
    return cls == "PRIVATE" or cls == "MAPPED"
end

-- Extract a C++ address from an slua __tostring string. BugB: this build's tostring can carry BOTH
-- the per-instance heap address AND a constant class/vtable pointer (same for every instance, image
-- range). The old "first 16 hex after ': '" grabbed the class pointer for most meshes (one junk addr
-- 0x7FF4DDD7CCF8 shared by 7817 meshes). Fix: scan every 8..16-hex run and PREFER the one that lands
-- in a heap region; fall back to the first valid pointer only tagged non-heap so the caller can skip.
-- Returns addr, kind ("heap" | "ptr") or nil.
local function extractAddr(text)
    if type(text) ~= "string" then return nil, nil end
    local firstValid = nil
    for hex in text:gmatch("%x+") do
        if #hex >= 8 and #hex <= 16 then
            local v = castHex(hex)
            if v ~= nil and ptrOk(v) then
                if inHeap(v) then return v, "heap" end
                if firstValid == nil then firstValid = v end
            end
        end
    end
    if firstValid ~= nil then return firstValid, "ptr" end
    return nil, nil
end

-- Returns the raw C++ address (Lua number) of an slua UObject, how it was found, the raw tostring,
-- and whether the address is heap-resident (only heap addresses are safe to follow as instances).
local function rawAddr(obj)
    local okTs, text = pcall(tostring, obj)
    text = (okTs and type(text) == "string") and text or nil
    local addr, kind = extractAddr(text)
    if addr ~= nil then return addr, "tostring:" .. tostring(kind), text, kind == "heap" end
    for _, name in ipairs(ADDR_METHODS) do
        local method = get(obj, name)
        if type(method) == "function" then
            local okc, res = pcall(method, obj)
            if okc and res ~= nil then
                if type(res) == "number" then
                    local okv, v = pcall(function() return tonumber(S.ffi.cast("uintptr_t", res)) end)
                    if okv and v ~= nil and v ~= 0 and ptrOk(v) then return v, name, text, inHeap(v) end
                else
                    local p, k2 = extractAddr(tostring(res))
                    if p ~= nil then return p, name, text, k2 == "heap" end
                end
            end
        end
    end
    return nil, "none", text, false
end

-- Every distinct 8..16-hex pointer appearing in an slua object's tostring (the box address, and any
-- other pointer the format carries). Used as wrapper candidates to deref to the real engine object.
local function boxAddrsOf(obj)
    local out, seen = {}, {}
    local okTs, text = pcall(tostring, obj)
    if okTs and type(text) == "string" then
        for hex in text:gmatch("%x+") do
            if #hex >= 8 and #hex <= 16 then
                local v = castHex(hex)
                if v ~= nil and ptrOk(v) and not seen[v] then seen[v] = true; out[#out + 1] = v end
            end
        end
    end
    return out, (okTs and type(text) == "string") and text or nil
end

-- Given an slua object, produce anchor addresses to try as a USkeletalMesh (or its component): each
-- box address from tostring, PLUS *(box+off) for the proven wrapper offsets (the real engine object).
-- how() labels where each came from, for the probe. Does not resolve -- the caller self-validates.
local function anchorsOf(obj, label)
    local anchors = {}
    local boxes, text = boxAddrsOf(obj)
    for _, box in ipairs(boxes) do
        anchors[#anchors + 1] = { addr = box, how = label .. ":box", region = regionClass(box) }
        for _, off in ipairs(K.WRAP_OFFS) do
            local real = readPtrAt(box + off)
            if real ~= nil and ptrOk(real) then
                anchors[#anchors + 1] = {
                    addr = real, how = format("%s:box+0x%X", label, off), region = regionClass(real),
                }
            end
        end
    end
    return anchors, text
end

-- Geometry resolution ----------------------------------------------------------

-- A float at absolute addr (little-endian IEEE754). nil when unreadable or not finite.
local function readF32At(addr)
    if not readMem(addr, 4) then return nil end
    local f = tonumber(S.ffi.cast("float*", S.buf)[0])
    if f ~= f then return nil end                 -- NaN
    if f == math.huge or f == -math.huge then return nil end
    return f
end

-- Read up to K.VERT_SAMPLE vertices from a position buffer (dataPtr, n, stride 12), returning a
-- bounding box and whether they are finite+sane. Used to accept/reject a candidate buffer.
local function sampleVerts(dataPtr, n)
    local take = math.min(n, K.VERT_SAMPLE)
    local minx, miny, minz = math.huge, math.huge, math.huge
    local maxx, maxy, maxz = -math.huge, -math.huge, -math.huge
    local read = 0
    local first = {}
    local seenV, distinct = {}, 0
    for i = 0, take - 1 do
        local base = dataPtr + i * K.POS_STRIDE
        local x = readF32At(base)
        local y = readF32At(base + 4)
        local z = readF32At(base + 8)
        if x == nil or y == nil or z == nil then
            return nil
        end
        if math.abs(x) > K.COORD_MAX or math.abs(y) > K.COORD_MAX or math.abs(z) > K.COORD_MAX then
            return nil
        end
        local key = format("%.3f,%.3f,%.3f", x, y, z)
        if not seenV[key] then seenV[key] = true; distinct = distinct + 1 end
        if x < minx then minx = x end
        if y < miny then miny = y end
        if z < minz then minz = z end
        if x > maxx then maxx = x end
        if y > maxy then maxy = y end
        if z > maxz then maxz = z end
        read = read + 1
        if i < 6 then first[#first + 1] = { x = x, y = y, z = z } end
    end
    if read == 0 then return nil end
    local dx, dy, dz = maxx - minx, maxy - miny, maxz - minz
    local diag = math.sqrt(dx * dx + dy * dy + dz * dz)
    return {
        read = read, distinct = distinct, diag = diag, first = first,
        min = { minx, miny, minz }, max = { maxx, maxy, maxz },
    }
end

-- Scan a FSkeletalMeshLODRenderData (at lod0) for the real FPositionVertexBuffer. Layout (confirmed
-- from 6 in-game lod0 dumps, UE5.7 NetEase build):
--   +0x00 VertexData(FStaticMeshVertexDataInterface*)  == 0  (CPU container freed on cooked meshes)
--   +0x08 Data(uint8*)                                 != 0  (page-aligned allocation, the positions)
--   +0x10 Stride(u32==12)  +0x14 NumVertices(u32)
-- So the DISCRIMINATOR is Data(o-8), not VertexData. Round-2 required BOTH pointers non-null and so
-- rejected EVERY real buffer (VertexData is always null here). The genuine test is: Data(o-8) is a
-- valid pointer AND its NumVertices*FVector3f read back as finite, sane, mostly-distinct floats -- that
-- self-validates CPU readability. The old N=12 false positive is still rejected (MIN_VERTS=64 + the
-- distinct/bbox gate). If Data is null, or non-null but the vertices do NOT read back (RPM fails or
-- garbage), the positions are not CPU-accessible => GPU-only (needs a GPU readback / RenderDoc).
-- Returns rec { posData, numVerts, vertexDataPtr, dataNull, unreadable, bbox, sigOff, cands } or
-- (nil, cands). cands lists every Stride==12 hit for offline calibration.
local function findPositionBuffer(lod0)
    local best, gpu = nil, nil
    local cands = {}
    local o = 16  -- skip RenderSections TArray; the two pointers sit before the stride word
    while o <= K.LOD_WINDOW do
        local stride = readU32At(lod0 + o)
        if stride == K.POS_STRIDE then
            local n = readU32At(lod0 + o + 4)
            if n ~= nil and n >= 1 and n <= K.MAX_VERTS then
                local dataPtr = readPtrAt(lod0 + o - 8) or 0
                local vertexDataPtr = readPtrAt(lod0 + o - 16) or 0
                local cand = { off = o, n = n, dataPtr = dataPtr, vertexDataPtr = vertexDataPtr, ok = false }
                if n >= K.MIN_VERTS then
                    local bbox = ptrOk(dataPtr) and sampleVerts(dataPtr, n) or nil
                    if bbox ~= nil and bbox.distinct >= K.DISTINCT_MIN
                        and bbox.diag >= K.BBOX_MIN and bbox.diag <= K.BBOX_MAX then
                        cand.ok = true; cand.diag = bbox.diag; cand.distinct = bbox.distinct
                        if best == nil or n > best.numVerts then
                            best = {
                                posData = dataPtr, numVerts = n, vertexDataPtr = vertexDataPtr,
                                dataNull = false, bbox = bbox, sigOff = o,
                            }
                        end
                    else
                        -- Data null, or non-null but not CPU-readable => positions are GPU-only. Keep
                        -- the largest-N such candidate so the verdict carries its real pointer state.
                        if gpu == nil or n > gpu.numVerts then
                            gpu = {
                                posData = dataPtr, numVerts = n, vertexDataPtr = vertexDataPtr,
                                dataNull = true, unreadable = ptrOk(dataPtr), bbox = nil, sigOff = o,
                            }
                        end
                    end
                end
                if #cands < K.MAX_CANDS then cands[#cands + 1] = cand end
            end
        end
        o = o + 4
    end
    local rec = best or gpu
    if rec ~= nil then rec.cands = cands end
    return rec, cands
end

-- Validate that (data, num, stride) is a triangle index buffer for a mesh of numVerts vertices: every
-- sampled index reads back, is < numVerts, the max reaches into the vertex range, and there are several
-- distinct values. stride is 2 (uint16) or 4 (uint32). Rejects a random pointer or a wrong element size.
local function validateIndices(data, num, stride, numVerts)
    local samples = math.min(num, K.IDX_SAMPLE)
    local step = math.max(1, floor(num / samples))
    local maxIdx, reads = -1, 0
    local distinct, nd = {}, 0
    local i = 0
    while i < num do
        local addr = data + i * stride
        local idx = (stride == 2) and readU16At(addr) or readU32At(addr)
        if idx == nil then return false end                 -- tail not resident / unreadable
        if idx >= numVerts then return false end            -- out of range => wrong buffer or wrong stride
        if idx > maxIdx then maxIdx = idx end
        if not distinct[idx] then distinct[idx] = true; nd = nd + 1 end
        reads = reads + 1
        i = i + step
    end
    if reads < 3 then return false end
    if maxIdx < floor(numVerts * K.IDX_SPAN_FRAC) then return false end   -- doesn't span the mesh
    if nd < math.min(reads, 8) then return false end        -- all-equal / degenerate
    return true
end

-- Hunt the FSkeletalMeshLODRenderData (lod0) for the triangle index buffer. The container holds a
-- pointer to a FRawStaticIndexBuffer16or32 whose storage is a TArray { Data(ptr), Num(i32), Max(i32) }.
-- We test, at every slot in lod0, both the direct {ptr,count} pair AND one deref level (ptr -> object,
-- scan its head for {Data,Num}). stride (2/4) is probed since this build may use either. Returns
-- { data, num, stride } or nil. Self-validating => robust to this NetEase build moving the offsets.
local function findIndexBuffer(lod0, numVerts)
    if numVerts < 3 then return nil end
    local maxNum = numVerts * K.IDX_MAX_RATIO
    local probes = 0
    local function tryPair(data, num)
        if data == nil or num == nil then return nil end
        if not (ptrOk(data) and inHeap(data)) then return nil end
        if num < numVerts or num > maxNum or (num % 3) ~= 0 then return nil end
        probes = probes + 1
        if probes > K.IDX_MAX_PROBE then return nil end
        if validateIndices(data, num, 4, numVerts) then return { data = data, num = num, stride = 4 } end
        if validateIndices(data, num, 2, numVerts) then return { data = data, num = num, stride = 2 } end
        return nil
    end
    local o = 0
    while o <= K.LOD_WINDOW and probes <= K.IDX_MAX_PROBE do
        local r = tryPair(readPtrAt(lod0 + o), readU32At(lod0 + o + 8))
        if r ~= nil then return r end
        local P = readPtrAt(lod0 + o)
        if ptrOk(P) and inHeap(P) then
            local q = 0
            while q <= K.IDX_OBJ_WINDOW and probes <= K.IDX_MAX_PROBE do
                local r2 = tryPair(readPtrAt(P + q), readU32At(P + q + 8))
                if r2 ~= nil then return r2 end
                q = q + 4
            end
        end
        o = o + 4
    end
    return nil
end

-- Calibration dump for the buffers we have NOT yet decoded (UV/tangents in FStaticMeshVertexBuffer,
-- skin weights in FSkinWeightVertexBuffer). Lists every heap pointer in lod0 with a byte/float peek and
-- flags u32 words that equal NumVertices (a strong anchor: every vertex buffer carries that count). This
-- is what the position buffer's offsets were recovered from; the UV/skin offsets come the same way.
local function dumpGeomCalib(name, lod0, numVerts, idx)
    S.geomDumps = S.geomDumps or 0
    if S.geomDumps >= K.MAX_GEOM then return end
    S.geomDumps = S.geomDumps + 1
    local lines = {}
    lines[#lines + 1] = format("lod0=0x%X  NumVertices=%d", lod0, numVerts)
    if idx ~= nil then
        lines[#lines + 1] = format("index buffer FOUND: Data=0x%X Num=%d stride=%d (tris=%d)",
            idx.data, idx.num, idx.stride, floor(idx.num / 3))
    else
        lines[#lines + 1] = "index buffer: NOT found by signature (see candidates below)"
    end
    lines[#lines + 1] = "-- lod0 words (offset : u32 : note) --"
    local o = 0
    while o <= K.LOD_WINDOW do
        local w = readU32At(lod0 + o)
        local note = ""
        if w == numVerts then note = "== NumVertices (vertex-buffer count anchor)" end
        local p = readPtrAt(lod0 + o)
        if ptrOk(p) and inHeap(p) then
            local peek = {}
            if readMem(p, K.GEOM_PEEK) then
                for b = 0, K.GEOM_PEEK - 1 do
                    peek[#peek + 1] = format("%02X", tonumber(S.ffi.cast("uint8_t*", S.buf)[b]))
                end
            end
            local f0 = readF32At(p)
            local f1 = readF32At(p + 4)
            note = format("ptr=0x%X heap peek=[%s] f=(%s,%s) %s", p,
                table.concat(peek, " "), tostring(f0), tostring(f1), note)
        end
        if note ~= "" then
            lines[#lines + 1] = format("  +0x%03X : %-10s : %s", o, tostring(w), note)
        end
        o = o + 4
    end
    pcall(writeFile, "mesh_geom_" .. safeName(name) .. ".txt",
        "[AbsruMeshDump] geometry-buffer calibration (UV/tangents/skin offsets TBD)  at=" .. stampNow()
        .. "\n" .. tostring(name) .. "\n\n" .. table.concat(lines, "\n") .. "\n")
end

-- Given a candidate FSkeletalMeshRenderData pointer, read LODRenderData (TArray) at some offset in
-- its first RD_WINDOW bytes, follow element[0], and look for the position buffer. Returns a resolved
-- record augmented with rdOff/lodCount/lod0, or nil.
local function resolveRenderData(rd)
    local o = 0
    local diag = nil
    while o <= K.RD_WINDOW do
        local dataArr = readPtrAt(rd + o)
        local num = readU32At(rd + o + 8)
        local maxN = readU32At(rd + o + 12)
        if ptrOk(dataArr) and num ~= nil and num >= 1 and num <= K.MAX_LODS
            and maxN ~= nil and maxN >= num and maxN <= K.MAX_LODS + 4 then
            local lod0 = readPtrAt(dataArr)           -- TIndirectArray stores T* elements
            if ptrOk(lod0) then
                local rec, cands = findPositionBuffer(lod0)
                if rec ~= nil then
                    rec.rdOff = o
                    rec.lodCount = num
                    rec.lod0 = lod0
                    return rec
                elseif diag == nil and cands ~= nil and #cands > 0 then
                    -- a plausible LOD array whose lod0 has Stride==12 hits but none validated:
                    -- keep it so beginMesh can dump the candidates + a lod0 word window for calibration
                    diag = { isDiag = true, rdOff = o, lodCount = num, lod0 = lod0, cands = cands }
                end
            end
        end
        o = o + 8
    end
    return diag
end

-- Walk the USkeletalMesh (anchor addr) for the FSkeletalMeshRenderData pointer that leads to a valid
-- position buffer. Scans the first SMESH_WINDOW bytes as 8-byte slots; returns the resolved record
-- (with rdPtr / smeshOff) or nil. A "dataNull" record (GPU-only) is accepted as the answer too, so a
-- stripped CPU copy is reported rather than looping.
local function resolveMesh(anchor)
    local o = 0
    local gpuFallback, diagFallback = nil, nil
    while o <= K.SMESH_WINDOW do
        local rd = readPtrAt(anchor + o)
        if ptrOk(rd) then
            local rec = resolveRenderData(rd)
            if rec ~= nil then
                rec.rdPtr = rd
                rec.smeshOff = o
                if rec.isDiag then
                    if diagFallback == nil then diagFallback = rec end
                elseif rec.dataNull then
                    if gpuFallback == nil then gpuFallback = rec end
                else
                    return rec                          -- real CPU-resident position buffer
                end
            end
        end
        o = o + 8
    end
    return gpuFallback or diagFallback                   -- GPU-only, else a calibration diagnostic, else nil
end

-- slua: find skeletal mesh assets of the player / preview actors -----------------

local function pack(...)
    return { n = select("#", ...), ... }
end

local function pickArray(results)
    for i = 2, results.n do
        local v = results[i]
        if v ~= nil and (type(v) == "table" or (type(v) == "userdata" and type(get(v, "Num")) == "function")) then
            return v
        end
    end
    return nil
end

local function worldCtx()
    if type(GetContextObject) == "function" then
        local ok, v = pcall(GetContextObject)
        if ok and v ~= nil then return v end
    end
    local me = nil
    pcall(function() me = Game and Game.me end)
    return me
end

-- The skeletal mesh asset of a component (several slua spellings; UPROPERTY then getter).
local function meshAssetOf(comp)
    for _, field in ipairs({ "SkeletalMesh", "SkinnedAsset", "SkeletalMeshAsset" }) do
        local v = get(comp, field)
        if v ~= nil and type(v) ~= "function" then return v end
    end
    for _, method in ipairs({ "GetSkeletalMeshAsset", "GetSkinnedAsset" }) do
        local ok, v = callMethod(comp, method)
        if ok and v ~= nil then return v end
    end
    return nil
end

-- Candidate actors: the player character + any configured preview actor class (wardrobe preview).
local function gatherActors(ctx)
    local actors, seen = {}, {}
    local function add(a)
        if a == nil then return end
        local key = tostring(a)
        if seen[key] then return end
        seen[key] = true
        actors[#actors + 1] = a
    end
    local statics = importSafe("GameplayStatics")
    if statics ~= nil then
        local okC, char = pcall(function() return statics.GetPlayerCharacter(ctx, 0) end)
        if okC then add(char) end
        local okP, pawn = pcall(function() return statics.GetPlayerPawn(ctx, 0) end)
        if okP then add(pawn) end
        for _, name in ipairs(S.previewClasses or {}) do
            local cls = importSafe(name)
            if cls ~= nil then
                local results = pack(pcall(function() return statics.GetAllActorsOfClass(ctx, cls, {}) end))
                if results[1] then
                    local list = pickArray(results)
                    for i = 0, count(list) - 1 do add(item(list, i)) end
                end
            end
        end
    end
    local me = nil
    pcall(function() me = Game and Game.me end)
    add(me)
    return actors
end

-- Returns a list of { mesh = sluaUSkeletalMesh, name = meshName, comp = component } for every distinct
-- skeletal mesh asset currently loaded on the candidate actors.
local function gatherMeshes(ctx)
    local out, seenMesh = {}, {}
    local lib = importSafe("SkeletalMeshComponent")
    for _, actor in ipairs(gatherActors(ctx)) do
        local results = pack(pcall(function() return actor:K2_GetComponentsByClass(lib) end))
        local list = results[1] and pickArray(results) or nil
        for i = 0, count(list) - 1 do
            local comp = item(list, i)
            local mesh = comp ~= nil and meshAssetOf(comp) or nil
            if mesh ~= nil then
                local name = objectName(mesh)
                if type(name) == "string" and name ~= "" and name ~= "None" and not seenMesh[name] then
                    seenMesh[name] = true
                    out[#out + 1] = { mesh = mesh, name = name, comp = comp }
                    if #out >= K.MAX_MESHES then return out end
                end
            end
        end
    end
    return out
end

-- Dump + probe -----------------------------------------------------------------

local function bbLine(bbox)
    if bbox == nil then return "n/a" end
    return format("diag=%.2f min=(%.1f,%.1f,%.1f) max=(%.1f,%.1f,%.1f) sampled=%d",
        bbox.diag, bbox.min[1], bbox.min[2], bbox.min[3],
        bbox.max[1], bbox.max[2], bbox.max[3], bbox.read)
end

-- Format every Stride==12 candidate of a lod0 for the probe (offline calibration of the real offset).
local function candLines(cands)
    if cands == nil or #cands == 0 then return "    (no Stride==12 candidates)" end
    local parts = {}
    for _, c in ipairs(cands) do
        parts[#parts + 1] = format("    +0x%-4X n=%-8d data=0x%X vdata=0x%X%s",
            c.off, c.n, c.dataPtr, c.vertexDataPtr,
            c.ok and format("  [ACCEPTED diag=%.2f distinct=%d]", c.diag or 0, c.distinct or 0) or "")
    end
    return table.concat(parts, "\n")
end

-- Dump lod0 as (offset, u64, u32, u32) rows so the real FPositionVertexBuffer layout can be read off
-- offline when the heuristic missed it. Capped (K.MAX_HEX files) to avoid spamming the log folder.
local function dumpLodWords(name, lod0)
    if (S.hexDumps or 0) >= K.MAX_HEX then return end
    S.hexDumps = (S.hexDumps or 0) + 1
    local lines = {
        "[AbsruMeshDump] lod0 word dump  mesh=" .. tostring(name)
            .. "  lod0=0x" .. format("%X", lod0) .. "  at=" .. stampNow(),
        "look for Stride(12)+NumVertices and the two heap pointers just before it",
        "offset |            u64 |       u32a       u32b",
    }
    local o = 0
    while o < K.LOD_WINDOW do
        local p = readPtrAt(lod0 + o)
        if p == nil then break end
        local a = readU32At(lod0 + o)
        local b = readU32At(lod0 + o + 4)
        lines[#lines + 1] = format("+0x%03X | 0x%013X | %10s %10s",
            o, p, tostring(a or "?"), tostring(b or "?"))
        o = o + 8
    end
    pcall(writeFile, "mesh_lod_" .. safeName(name) .. ".txt", table.concat(lines, "\n") .. "\n")
end

local function appendProbe(entry)
    S.probeLines = S.probeLines or {}
    if #S.probeLines < K.MAX_PROBE then
        S.probeLines[#S.probeLines + 1] = entry
    else
        S.probeOverflow = (S.probeOverflow or 0) + 1
    end
    local overflow = S.probeOverflow and ("\n\n... +" .. tostring(S.probeOverflow)
        .. " more meshes (probe capped at " .. tostring(K.MAX_PROBE) .. ")") or ""
    pcall(writeFile, "mesh_probe.txt",
        "[AbsruMeshDump] probe  at=" .. stampNow() .. "\n"
        .. "regions=" .. tostring(S.scanRegions and #S.scanRegions or 0)
        .. " meshes_seen=" .. tostring(S.probedCount or 0) .. " captured=" .. tostring(S.captured) .. "\n\n"
        .. table.concat(S.probeLines, "\n") .. overflow .. "\n")
end

-- Record why a buffer was rejected (Round-5 calibration), capped.
local function logReject(name, reason)
    S.rejects = S.rejects or {}
    if #S.rejects >= K.MAX_REJECT then return end
    S.rejects[#S.rejects + 1] = tostring(name) .. ": " .. tostring(reason)
    pcall(writeFile, "mesh_rejected.txt",
        "[AbsruMeshDump] buffers rejected by the whole-buffer quality gate  at=" .. stampNow() .. "\n"
        .. "(dropped = outlier/NaN verts removed from .obj; reject = whole buffer discarded, retried)\n\n"
        .. table.concat(S.rejects, "\n") .. "\n")
end

-- Finalize: write the .obj (v + optional faces) and the raw .bin files once both stages have run.
local function finalizeJob(job)
    local n = job.rec.numVerts
    local safe = safeName(job.name)
    local idx = job.rec.idx
    local faceInfo = (idx == nil) and "positions only (no index buffer found)"
        or (job.idxBad and "positions only (index buffer found but indices out of range)"
            or format("%d faces from a %d-bit index buffer", #job.faceParts, idx.stride * 8))
    local header = table.concat({
        "# AbsoluteRU TASK-059 render-geometry dump: " .. tostring(job.name),
        "# source: FSkeletalMeshLODRenderData[0] (live memory, render buffers)",
        "# Unreal units (cm), Z up, left-handed; " .. faceInfo,
        "# vertices=" .. tostring(job.kept) .. "/" .. tostring(n)
            .. (job.bad > 0 and (" (" .. tostring(job.bad) .. " outlier verts flagged)") or "")
            .. (job.short and " (SHORT: buffer ended early)" or ""),
        "o " .. safe,
    }, "\n")
    local body = header .. "\n" .. table.concat(job.objParts, "\n") .. "\n"
    if idx ~= nil and not job.idxBad and #job.faceParts > 0 then
        body = body .. table.concat(job.faceParts, "\n") .. "\n"
    end
    pcall(writeFile, safe .. ".obj", body)
    pcall(writeFile, safe .. ".bin", table.concat(job.binParts))           -- raw FVector3f positions
    if idx ~= nil and #job.idxBin > 0 then
        pcall(writeFile, safe .. ".index.bin", table.concat(job.idxBin))   -- raw index buffer
    end
end

-- Stream the whole lod0 geometry into an OBJ + raw .bin files, frame-budgeted across ticks. Two stages:
--   "pos" -- NumVertices * FVector3f. Written in order (so index i maps to OBJ vertex i+1, keeping faces
--            valid). The first-48 sample that admitted the buffer can read clean while the TAIL is garbage,
--            so the WHOLE buffer is validated here: a vertex with |coord|>COORD_HARD or NaN/Inf is flagged;
--            if flagged verts exceed BAD_RATIO_MAX of N => reject; if distinct X < UNIQ_FRAC*N (uniform
--            repeat) => reject; if RPM truncates below PARTIAL_MIN_FRAC of N (partial page) => reject.
--   "idx" -- Num indices (uint16/uint32) -> triangle faces "f a b c" (1-based) + a raw index.bin. Any
--            index >= N aborts faces (positions still kept). Skipped when no index buffer was found.
-- Returns "ok" (written + captured), "more" (budget hit, resume next tick), or "reject" (discarded; retry).
local function streamPositions(job, deadline)
    local rec = job.rec
    local n = rec.numVerts
    local xNeed = math.max(K.UNIQ_MIN, floor(n * K.UNIQ_FRAC))
    local HARD = K.COORD_HARD
    while job.vi < n do
        local remaining = n - job.vi
        local take = math.min(remaining, K.READ_VERTS)
        local got = readChunk(rec.posData + job.vi * K.POS_STRIDE, take * K.POS_STRIDE)
        local haveVerts = floor(got / K.POS_STRIDE)
        if haveVerts <= 0 then job.short = true; break end
        local fp = S.ffi.cast("float*", S.scanBuf)
        local objParts = job.objParts
        local xset = job.xset
        for i = 0, haveVerts - 1 do
            local x, y, z = tonumber(fp[i * 3]), tonumber(fp[i * 3 + 1]), tonumber(fp[i * 3 + 2])
            local bad = x ~= x or y ~= y or z ~= z                     -- NaN
                or x == math.huge or x == -math.huge or y == math.huge or y == -math.huge
                or z == math.huge or z == -math.huge
                or x > HARD or x < -HARD or y > HARD or y < -HARD or z > HARD or z < -HARD
            -- Write EVERY vertex in order so index i -> OBJ vertex i+1 stays aligned (faces need this).
            objParts[#objParts + 1] = format("v %.5f %.5f %.5f", x, y, z)
            if bad then
                job.bad = job.bad + 1
            elseif not job.diverse then
                local key = format("%.4f", x)
                if not xset[key] then
                    xset[key] = true
                    job.xdistinct = job.xdistinct + 1
                    if job.xdistinct >= xNeed then job.diverse = true; job.xset = {} end
                end
            end
        end
        job.binParts[#job.binParts + 1] = S.ffi.string(S.scanBuf, haveVerts * K.POS_STRIDE)
        job.kept = job.kept + haveVerts
        job.vi = job.vi + haveVerts
        if haveVerts < take then job.short = true; break end
        if nowMs() >= deadline then return "more" end
    end
    -- whole-buffer verdict
    local badRatio = n > 0 and (job.bad / n) or 1
    local readFrac = n > 0 and (job.vi / n) or 0
    if badRatio > K.BAD_RATIO_MAX then
        logReject(job.name, format("garbage: %d/%d verts out-of-range/NaN (%.1f%% > %.0f%%)",
            job.bad, n, badRatio * 100, K.BAD_RATIO_MAX * 100))
        return "reject"
    end
    if not job.diverse and job.xdistinct < xNeed then
        logReject(job.name, format("degenerate: distinct X=%d < needed %d (uniform/repeat buffer)",
            job.xdistinct, xNeed))
        return "reject"
    end
    if job.short and readFrac < K.PARTIAL_MIN_FRAC then
        logReject(job.name, format("GPU-partial: only %d/%d verts resident (%.1f%% < %.0f%%); page not fully mapped",
            job.vi, n, readFrac * 100, K.PARTIAL_MIN_FRAC * 100))
        return "reject"
    end
    job.stage = "idx"       -- positions accepted; move on to faces (or finalize if no index buffer)
    return "more"
end

local function streamIndices(job, deadline)
    local idx = job.rec.idx
    local n = job.rec.numVerts
    if idx == nil then finalizeJob(job); return "ok" end
    local stride = idx.stride
    while job.ii < idx.num do
        local remaining = idx.num - job.ii
        local take = math.min(remaining, K.READ_IDX)
        take = take - (take % 3)                              -- whole triangles per chunk
        if take <= 0 then break end
        local got = readChunk(idx.data + job.ii * stride, take * stride)
        local have = floor(got / stride)
        have = have - (have % 3)
        if have <= 0 then job.idxBad = true; break end
        local faceParts = job.faceParts
        if stride == 2 then
            local p = S.ffi.cast("uint16_t*", S.scanBuf)
            for t = 0, have - 1, 3 do
                local a, b, c = tonumber(p[t]), tonumber(p[t + 1]), tonumber(p[t + 2])
                if a >= n or b >= n or c >= n then job.idxBad = true; break end
                faceParts[#faceParts + 1] = format("f %d %d %d", a + 1, b + 1, c + 1)
            end
        else
            local p = S.ffi.cast("uint32_t*", S.scanBuf)
            for t = 0, have - 1, 3 do
                local a, b, c = tonumber(p[t]), tonumber(p[t + 1]), tonumber(p[t + 2])
                if a >= n or b >= n or c >= n then job.idxBad = true; break end
                faceParts[#faceParts + 1] = format("f %d %d %d", a + 1, b + 1, c + 1)
            end
        end
        job.idxBin[#job.idxBin + 1] = S.ffi.string(S.scanBuf, have * stride)
        job.ii = job.ii + have
        if job.idxBad then break end
        if have < take then break end
        if nowMs() >= deadline then return "more" end
    end
    if job.idxBad then
        job.faceParts = {}       -- drop faces; keep positions
        logReject(job.name .. " (faces)", "index out of range; wrote positions only")
    end
    finalizeJob(job)
    return "ok"
end

local function streamStep(job)
    local deadline = nowMs() + S.scanBudgetMs
    if job.stage == "pos" then
        local r = streamPositions(job, deadline)
        if r ~= "more" or job.stage ~= "idx" then return r end
        -- fall through into the index stage if there is still budget
        if nowMs() >= deadline then return "more" end
    end
    return streamIndices(job, deadline)
end

-- Treat compReal as a real USkeletalMeshComponent and find its SkeletalMesh: scan the first
-- COMP_WINDOW bytes for a heap pointer that resolves as a skeletal mesh (self-validating; the
-- USkinnedMeshComponent SkeletalMesh/SkinnedAsset UObject* offset is unknown but this finds it).
-- Prefers a CPU-valid buffer; falls back to a diagnostic/GPU-only hit (still the right mesh object).
local function scanComponentForMesh(compReal)
    local o, tries = 0, 0
    local fallback = nil
    while o <= K.COMP_WINDOW and tries < K.COMP_TRIES do
        local p = readPtrAt(compReal + o)
        if ptrOk(p) and inHeap(p) then
            tries = tries + 1
            local rec = resolveMesh(p)
            if rec ~= nil then
                rec.meshFrom = format("comp+0x%X->0x%X", o, p)
                if not rec.isDiag and not rec.dataNull then return rec end
                if fallback == nil then fallback = rec end
            end
        end
        o = o + 8
    end
    return fallback
end

-- Resolve one enumerated mesh to a geometry record, trying (in order): the mesh object's anchors
-- (box + wrapper-derefs), the component's anchors, then scanning each heap anchor AS a component for
-- the mesh pointer. A CPU-valid record wins; otherwise the best diagnostic/GPU-only is returned so
-- the probe still gets calibration data. Fills diag[] with what was tried. Returns rec or nil.
local function resolveEntry(entry, diag)
    local anchors = {}
    local mTxt, cTxt
    do
        local ma, mt = anchorsOf(entry.mesh, "mesh"); mTxt = mt
        for _, a in ipairs(ma) do anchors[#anchors + 1] = a end
    end
    if entry.comp ~= nil then
        local ca, ct = anchorsOf(entry.comp, "comp"); cTxt = ct
        for _, a in ipairs(ca) do anchors[#anchors + 1] = a end
    end
    diag[#diag + 1] = "  mesh tostring: " .. tostring(mTxt and mTxt:sub(1, 90) or "nil")
    diag[#diag + 1] = "  comp tostring: " .. tostring(cTxt and cTxt:sub(1, 90) or "nil")
    for _, a in ipairs(anchors) do
        diag[#diag + 1] = format("  anchor %-16s 0x%X region=%s", a.how, a.addr, tostring(a.region))
    end
    -- 1) direct: an anchor that IS the USkeletalMesh (box-deref lands on the real mesh object)
    local best = nil
    for _, a in ipairs(anchors) do
        local rec = resolveMesh(a.addr)
        if rec ~= nil then
            rec.anchorHow = a.how; rec.anchorAddr = a.addr
            if not rec.isDiag and not rec.dataNull then
                diag[#diag + 1] = "  -> RESOLVED direct via " .. a.how
                return rec
            end
            if best == nil then best = rec end
        end
    end
    -- 2) indirect: an anchor that is a real COMPONENT -> scan it for the mesh pointer
    for _, a in ipairs(anchors) do
        if inHeap(a.addr) then
            local rec = scanComponentForMesh(a.addr)
            if rec ~= nil then
                rec.anchorHow = a.how .. "/" .. tostring(rec.meshFrom)
                if not rec.isDiag and not rec.dataNull then
                    diag[#diag + 1] = "  -> RESOLVED via component scan " .. a.how .. " " .. tostring(rec.meshFrom)
                    return rec
                end
                if best == nil then best = rec end
            end
        end
    end
    if best ~= nil then
        diag[#diag + 1] = "  -> only a "
            .. (best.isDiag and "diagnostic (no CPU-valid buffer)" or "GPU-only") .. " record via "
            .. tostring(best.anchorHow)
    else
        diag[#diag + 1] = "  -> NOT resolved from any anchor"
    end
    return best
end

-- Log a mesh's probe line at most once (BugB: dedup so the probe can't grow to thousands of lines).
local function probeOnce(name, body)
    S.probed = S.probed or {}
    if S.probed[name] then return end
    S.probed[name] = true
    S.probedCount = (S.probedCount or 0) + 1
    appendProbe(body)
end

-- A mesh that will never resolve (no heap address, GPU-only) is retired immediately; an unresolved
-- one is retried up to MAX_FAIL times (it may load more fully later) then retired. Retiring = add to
-- S.seen so startPass stops re-queuing it (BugB: stops the per-pass re-probe explosion).
local function retire(name)
    S.seen[name] = true
end

local function failRetry(name)
    S.failCount = S.failCount or {}
    local c = (S.failCount[name] or 0) + 1
    S.failCount[name] = c
    if c >= K.MAX_FAIL then retire(name) end
end

-- A buffer that resolved but failed the whole-buffer quality gate (partial page / garbage tail) is
-- retried on later passes (the page may become fully resident as the user keeps browsing), then retired.
-- Returns true once it is retired for good. Not added to S.seen until success OR this retirement.
local function qfailRetry(name)
    S.qfailCount = S.qfailCount or {}
    local c = (S.qfailCount[name] or 0) + 1
    S.qfailCount[name] = c
    if c >= K.MAX_QFAIL then retire(name); return true end
    return false
end

-- Write the per-component address-resolution diagnostics to mesh_addr.txt (capped). This is the
-- calibration data for BugB: it shows this build's real tostring format, the box->real wrapper
-- derefs, each anchor's region, and which path (if any) resolved.
local function writeAddrDiag(name, diag)
    S.addrDiags = S.addrDiags or {}
    if #S.addrDiags >= K.MAX_ADDR_DIAG then return end
    S.addrDiags[#S.addrDiags + 1] = "MESH " .. tostring(name) .. "\n" .. table.concat(diag, "\n")
    pcall(writeFile, "mesh_addr.txt",
        "[AbsruMeshDump] address resolution (BugB calibration)  at=" .. stampNow() .. "\n"
        .. "wrapper offsets tried: 0x10(proven),0x08,0x18,0x28,0x30  (real engine obj = *(box+off))\n\n"
        .. table.concat(S.addrDiags, "\n\n") .. "\n")
end

-- Resolve one mesh's geometry and, if positions are readable, start streaming it. Returns "stream"
-- (job started, S.job set) or "done" (nothing to stream -> move on). Every outcome is probed once.
local function beginMesh(entry)
    local diag = {}
    local rec = resolveEntry(entry, diag)
    writeAddrDiag(entry.name, diag)
    local head = "MESH " .. tostring(entry.name) .. "  class=" .. tostring(className(entry.mesh))
        .. "  anchor=" .. (rec and rec.anchorHow and tostring(rec.anchorHow) or "none")
    if rec == nil then
        probeOnce(entry.name, head .. "\n  -> no anchor resolved to a skeletal mesh"
            .. " (see mesh_addr.txt; box->real wrapper deref found no heap instance)")
        failRetry(entry.name)
        return "done"
    end
    -- Diagnostic: a plausible LOD array whose lod0 had Stride==12 hits but none validated as a real
    -- CPU buffer. Dump the candidates + a lod0 word window so the offset can be recovered offline.
    if rec.isDiag then
        probeOnce(entry.name, head
            .. format("\n  rd=0x%X(+0x%X)  lodCount=%d  lod0=0x%X  (no CPU-valid position buffer)",
                rec.rdPtr, rec.smeshOff, rec.lodCount, rec.lod0)
            .. "\n  Stride==12 candidates (none accepted):\n" .. candLines(rec.cands)
            .. "\n  -> lod0 word dump written to mesh_lod_" .. safeName(entry.name) .. ".txt (calibration)")
        dumpLodWords(entry.name, rec.lod0)
        failRetry(entry.name)
        return "done"
    end
    local detail = format("\n  rd=0x%X(+0x%X)  lodCount=%d  lod0=0x%X  posBufSig=+0x%X"
        .. "\n  NumVertices=%d  Data=0x%X  VertexData=0x%X  Stride=%d",
        rec.rdPtr, rec.smeshOff, rec.lodCount, rec.lod0, rec.sigOff,
        rec.numVerts, rec.posData, rec.vertexDataPtr or 0, K.POS_STRIDE)
    if rec.dataNull then
        local why = rec.unreadable
            and "Data pointer is set (0x" .. format("%X", rec.posData) .. ") but its vertices do NOT"
                .. " read back as sane floats (page not CPU-mapped)"
            or "Data pointer is null"
        probeOnce(entry.name, head .. detail
            .. "\n  Stride==12 candidates:\n" .. candLines(rec.cands)
            .. "\n  -> GPU-ONLY: " .. why .. " => positions are not CPU-accessible."
            .. "\n     Only a GPU readback (e.g. RenderDoc capture) could recover them.")
        retire(entry.name)
        return "done"
    end
    -- Round 6: also locate the triangle index buffer (faces -> solid body) and dump the remaining
    -- geometry buffers' calibration (UV/tangents/skin offsets not yet decoded for this build).
    local idx = findIndexBuffer(rec.lod0, rec.numVerts)
    rec.idx = idx
    dumpGeomCalib(entry.name, rec.lod0, rec.numVerts, idx)
    local idxNote = idx ~= nil
        and format("; index buffer Data=0x%X Num=%d stride=%d tris=%d -> writing faces + index.bin",
            idx.data, idx.num, idx.stride, floor(idx.num / 3))
        or "; index buffer NOT found (positions only; see mesh_geom_" .. safeName(entry.name) .. ".txt)"
    probeOnce(entry.name, head .. detail .. "\n  bbox " .. bbLine(rec.bbox)
        .. format(" distinct=%d", rec.bbox.distinct or 0)
        .. "\n  Stride==12 candidates:\n" .. candLines(rec.cands)
        .. "\n  first verts: " .. (function()
            local p = {}
            for _, v in ipairs(rec.bbox.first) do p[#p + 1] = format("(%.1f,%.1f,%.1f)", v.x, v.y, v.z) end
            return table.concat(p, " ")
        end)()
        .. "\n  -> CPU copy present; streaming " .. tostring(rec.numVerts) .. " positions to "
        .. safeName(entry.name) .. ".obj/.bin" .. idxNote)
    S.job = {
        name = entry.name, rec = rec, vi = 0, objParts = {}, binParts = {}, short = false,
        bad = 0, kept = 0, xset = {}, xdistinct = 0, diverse = false,
        stage = "pos", ii = 0, faceParts = {}, idxBin = {}, idxBad = false,
    }
    return "stream"
end

-- Progress / world -------------------------------------------------------------

local function writeProgress(status)
    local names = {}
    for name in pairs(S.capturedNames or {}) do names[#names + 1] = name end
    table.sort(names)
    pcall(writeFile, "mesh_progress.txt", table.concat({
        "[AbsruMeshDump] progress",
        "phase=" .. tostring(S.phase) .. " pass=" .. tostring(S.pass) .. " status=" .. tostring(status),
        "captured " .. tostring(S.captured) .. " costume mesh(es): " .. table.concat(names, ", "),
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

local function worldUp()
    local me = nil
    pcall(function() me = Game and Game.me end)
    if me ~= nil then return true end
    local mgr = nil
    pcall(function() mgr = Game and Game.NewUIManager end)
    return mgr ~= nil and importSafe("GameplayStatics") ~= nil
end

local function schedule(delay, step, quiet)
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

-- A mesh is "new" when neither captured this session nor already on disk from a prior session.
local function isNew(name)
    if S.seen[name] then return false end
    local exists = fileExists(S.dir .. safeName(name) .. ".obj")
    if exists == true then
        S.seen[name] = true
        return false
    end
    return true
end

-- Build the work queue of unseen meshes for this pass.
local function startPass()
    S.pass = S.pass + 1
    local ctx = worldCtx()
    local found = gatherMeshes(ctx)
    local queue = {}
    for _, entry in ipairs(found) do
        if isNew(entry.name) then
            queue[#queue + 1] = entry
        end
    end
    S.queue = queue
    S.qi = 1
    S.job = nil
    return #queue, #found
end

local function tick()
    if S.done or S.disabled then return end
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
        local ok, err = S.ensureSetup()
        if not ok then writeError("setup", err); return end
        S.phase = "scan"
    end
    if S.phase == "scan" then
        local newCount = startPass()
        writeProgress("pass " .. tostring(S.pass) .. ": " .. tostring(newCount) .. " new mesh(es)")
        if newCount == 0 then
            S.phase = "idle"
            schedule(K.RESCAN_SEC, tick)
            return
        end
        S.phase = "dump"
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "dump" then
        if S.job ~= nil then
            local status = streamStep(S.job)
            if status == "ok" then
                S.captured = S.captured + 1
                S.capturedNames[S.job.name] = true
                S.seen[S.job.name] = true
                writeProgress("captured " .. tostring(S.job.name))
                S.job = nil
                if S.once then
                    pcall(writeFile, "mesh_done.txt",
                        "[AbsruMeshDump] MeshOnce: first costume captured, stopping. at=" .. stampNow() .. "\n")
                    S.done = true
                    return
                end
            elseif status == "reject" then
                -- Did not pass the quality gate; retry on a later pass unless it is out of retries.
                local retired = qfailRetry(S.job.name)
                writeProgress((retired and "rejected (gave up) " or "rejected (will retry) ")
                    .. tostring(S.job.name))
                S.job = nil
            else
                maybeProgress("streaming " .. tostring(S.job.name))
            end
            schedule(K.STEP_SEC, tick)
            return
        end
        -- next queued mesh
        local entry = S.queue[S.qi]
        S.qi = S.qi + 1
        if entry == nil then
            writeProgress("pass " .. tostring(S.pass) .. " complete")
            S.phase = "idle"
            schedule(K.RESCAN_SEC, tick)
            return
        end
        local r = beginMesh(entry)       -- sets S.job on "stream"
        if r == "stream" then
            maybeProgress("begin " .. tostring(entry.name))
        end
        schedule(K.STEP_SEC, tick)
        return
    end
    if S.phase == "idle" then
        -- periodic re-walk: new costumes may have been shown (wardrobe preview) since the last pass
        S.phase = "scan"
        schedule(K.STEP_SEC, tick)
        return
    end
end

-- FFI + region setup -----------------------------------------------------------

local function enumScanRegions(ffi, k32)
    local bit = require("bit")
    local band = bit.band
    local mbi = ffi.new("AbsruMDMBI")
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
            if readable and writable and region >= 16 then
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
        } AbsruMDMBI;
        size_t VirtualQuery(const void* addr, AbsruMDMBI* buf, size_t len);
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
    S.scanCap = K.READ_VERTS * K.POS_STRIDE      -- >= one streaming read
    S.scanBuf = ffi.new("uint8_t[?]", S.scanCap)
    S.scanBudgetMs = math.min(tonumber(S.budgetMs) or 8, K.SCAN_BUDGET_MS)

    local okReg, image, private, mapped = pcall(enumScanRegions, ffi, k32)
    if not okReg or type(image) ~= "table" then
        return false, "regions: " .. tostring(image)
    end
    S.imgRegions, S.privRegions, S.mappedRegions = image, private, mapped or {}
    local combined = {}
    for _, list in ipairs({ private, S.mappedRegions, image }) do
        for _, entry in ipairs(list) do combined[#combined + 1] = entry end
    end
    S.scanRegions = combined
    -- Sorted committed-region index for inHeap()/regionClass(). A live UObject instance is heap-
    -- allocated (PRIVATE/MAPPED); an address in an IMAGE/module region is a class/vtable pointer, not
    -- an instance (BugB). The slua tostring address itself is a BOXED WRAPPER (see rawReal); the real
    -- engine object sits at *(wrapper+0x10), and only THAT lands in a heap region.
    local all = {}
    for _, entry in ipairs(private) do all[#all + 1] = { base = tonumber(entry.base), size = entry.size, cls = "PRIVATE" } end
    for _, entry in ipairs(S.mappedRegions) do all[#all + 1] = { base = tonumber(entry.base), size = entry.size, cls = "MAPPED" } end
    for _, entry in ipairs(image) do all[#all + 1] = { base = tonumber(entry.base), size = entry.size, cls = "IMAGE" } end
    table.sort(all, function(p, q) return p.base < q.base end)
    S.allSorted = all
    S.setupDone = true
    pcall(writeFile, "mesh_setup.txt", "[AbsruMeshDump] setup ok regions="
        .. tostring(#combined) .. " (priv=" .. tostring(#private) .. " mapped="
        .. tostring(#S.mappedRegions) .. " image=" .. tostring(#image) .. ") at=" .. stampNow() .. "\n")
    return true
end
S.ensureSetup = ensureSetup

-- Re-enumerate committed regions and rebuild the inHeap()/regionClass() index. Used ONLY by the offline
-- smoke: it builds synthetic UObjects AFTER ensureSetup's snapshot, so their fresh heap pages may not be
-- in it; refreshing makes inHeap() see them. In-game the objects already exist when regions are scanned.
local function rebuildRegions()
    local ffi = S.ffi
    local okK32, k32 = pcall(ffi.load, "kernel32")
    if not okK32 or k32 == nil then k32 = ffi.C end
    local okReg, image, private, mapped = pcall(enumScanRegions, ffi, k32)
    if not okReg or type(image) ~= "table" then return false end
    S.imgRegions, S.privRegions, S.mappedRegions = image, private, mapped or {}
    local all = {}
    for _, e in ipairs(private) do all[#all + 1] = { base = tonumber(e.base), size = e.size, cls = "PRIVATE" } end
    for _, e in ipairs(S.mappedRegions) do all[#all + 1] = { base = tonumber(e.base), size = e.size, cls = "MAPPED" } end
    for _, e in ipairs(image) do all[#all + 1] = { base = tonumber(e.base), size = e.size, cls = "IMAGE" } end
    table.sort(all, function(p, q) return p.base < q.base end)
    S.allSorted = all
    return true
end

local function arm(by, quiet)
    if S.armed or S.disabled or S.done then return S.armed end
    if not schedule(K.FIRST_DELAY, tick, quiet) then return false end
    S.armed = true
    pcall(writeFile, "mesh_start.txt", table.concat({
        "[AbsruMeshDump] armed", "version=" .. tostring(S.version), "armed_by=" .. tostring(by),
        "dir=" .. tostring(S.dir), "at=" .. stampNow(), "",
    }, "\n"))
    return true
end

-- Offline smoke: build a synthetic USkeletalMesh -> FSkeletalMeshRenderData -> LODRenderData[0] ->
-- FPositionVertexBuffer in ffi memory at real addresses, then run resolveMesh over this process via
-- RPM(GetCurrentProcess). A pass proves the pointer-follow + signature scan are correct; an in-game
-- miss is then a wrong assumption about resident data, not a logic bug.
function M._SmokeResolve()
    local ok, err = ensureSetup()
    if not ok then return { setupErr = tostring(err) } end
    local ffi = S.ffi
    local keep = {}
    local function alloc(n) local b = ffi.new("uint8_t[?]", n); keep[#keep + 1] = b; return b end
    local function A(b) return tonumber(ffi.cast("uintptr_t", b)) end
    local function wptr(b, o, v) ffi.cast("uint64_t*", ffi.cast("uint8_t*", b) + o)[0] = ffi.cast("uint64_t", v) end
    local function wu32(b, o, v) ffi.cast("uint32_t*", ffi.cast("uint8_t*", b) + o)[0] = v end
    local function wf32(b, o, v) ffi.cast("float*", ffi.cast("uint8_t*", b) + o)[0] = v end

    local N = 100
    local posBuf = alloc(N * 12)
    for i = 0, N - 1 do
        wf32(posBuf, i * 12, (i % 10) * 1.5)      -- plausible cm coords
        wf32(posBuf, i * 12 + 4, (i % 7) * 2.0)
        wf32(posBuf, i * 12 + 8, (i % 5) * 3.0)
    end
    -- FSkeletalMeshLODRenderData mirroring the real in-game layout: VertexData NULL, Data set.
    --   +0x20 VertexData=0, +0x28 Data=posBuf, +0x30 Stride=12, +0x34 NumVertices=100
    local lod0 = alloc(0x200)
    wptr(lod0, 0x20, 0)                 -- VertexData = null (cooked, as in-game)
    wptr(lod0, 0x28, A(posBuf))         -- Data (readable, 100 verts)
    wu32(lod0, 0x30, 12)                -- Stride
    wu32(lod0, 0x34, N)                 -- NumVertices (= 100, the real buffer)
    -- Decoy A (round-1 false positive: tiny NumVertices). Rejected by the MIN_VERTS floor.
    wptr(lod0, 0x40, 0)
    wptr(lod0, 0x48, A(posBuf))
    wu32(lod0, 0x50, 12)
    wu32(lod0, 0x54, 12)               -- N=12 < MIN_VERTS
    -- Decoy B (large NumVertices but Data points to unmapped memory). Must NOT be accepted (vertices
    -- do not read back) -> stays a GPU-only candidate, so best remains the real N=100 buffer.
    wptr(lod0, 0x60, 0)
    wptr(lod0, 0x68, 0xDEADBEE000)     -- unmapped Data (ptrOk but RPM fails)
    wu32(lod0, 0x70, 12)
    wu32(lod0, 0x74, 5000)
    -- TIndirectArray element pointer -> lod0
    local lodPtrs = alloc(16)
    wptr(lodPtrs, 0, A(lod0))
    -- FSkeletalMeshRenderData: LODRenderData TArray at +0x08
    local rd = alloc(0x80)
    wptr(rd, 0x08, A(lodPtrs))
    wu32(rd, 0x10, 1)                   -- Num
    wu32(rd, 0x14, 1)                   -- Max
    -- USkeletalMesh: render-data pointer at +0x100
    local mesh = alloc(0x1000)
    wptr(mesh, 0x100, A(rd))

    S.previewClasses = {}
    rebuildRegions()                    -- include the just-allocated synthetic objects in inHeap()
    local rec = resolveMesh(A(mesh))

    -- BugB path 1 (wrapper-deref): a box whose +0x10 points at the real mesh. readPtrAt(box+0x10)
    -- must give the mesh, and resolveMesh of that deref must validate.
    local box = alloc(0x40)
    wptr(box, 0x10, A(mesh))
    local derefOk = (readPtrAt(A(box) + 0x10) == A(mesh))
    local recWrap = resolveMesh(readPtrAt(A(box) + 0x10))

    -- BugB path 2 (component scan): a fake component holding the mesh UObject* at +0x40.
    -- scanComponentForMesh must find it and resolve the buffer.
    local comp = alloc(K.COMP_WINDOW + 0x40)
    wptr(comp, 0x40, A(mesh))
    local recComp = scanComponentForMesh(A(comp))

    -- Round-6 index buffer (allocated LAST so it cannot shift the addresses the resolve/comp tests above
    -- depend on): a pointer in lod0 (+0x80) -> FRawStaticIndexBuffer16or32 { Data, Num }. 300 uint32
    -- indices (100 triangles) cycling 0..N-1. findIndexBuffer must locate it via the one-level deref.
    local idxBuf = alloc(300 * 4)
    for i = 0, 299 do wu32(idxBuf, i * 4, i % N) end
    local idxObj = alloc(0x20)
    wptr(idxObj, 0x00, A(idxBuf))       -- TArray.Data
    wu32(idxObj, 0x08, 300)             -- TArray.Num
    wu32(idxObj, 0x0C, 300)             -- TArray.Max
    wptr(lod0, 0x80, A(idxObj))         -- FMultiSizeIndexContainer.IndexBuffer ptr
    rebuildRegions()                    -- include idxBuf/idxObj in inHeap()
    local idxFound = findIndexBuffer(A(lod0), N)

    return {
        ok = rec ~= nil and not rec.isDiag and not rec.dataNull,
        numVerts = rec and rec.numVerts,              -- must be 100 (decoy N=5000 rejected via VertexData=0)
        dataNull = rec and rec.dataNull,
        isDiag = rec and rec.isDiag,
        distinct = rec and rec.bbox and rec.bbox.distinct,
        bboxDiag = rec and rec.bbox and rec.bbox.diag,
        smeshOff = rec and rec.smeshOff,
        rdOff = rec and rec.rdOff,
        sigOff = rec and rec.sigOff,                   -- must be 0x30 (the real buffer, not 0x50)
        derefOk = derefOk,                             -- wrapper-deref read correct
        wrapOk = recWrap ~= nil and not recWrap.isDiag and not recWrap.dataNull,
        compOk = recComp ~= nil and not recComp.isDiag and not recComp.dataNull,
        compFrom = recComp and recComp.meshFrom,
        idxFound = idxFound ~= nil,
        idxNum = idxFound and idxFound.num,
        idxStride = idxFound and idxFound.stride,
        _keep = keep,
    }
end

-- Round-5 smoke for the whole-buffer quality gate. Builds three position buffers and runs streamStep:
--   good     -> "ok"      (all distinct, in range)
--   uniform  -> "reject"  (every X identical: uniqX=1, the Warrior_Pants/Hair failure)
--   garbage  -> "reject"  (> BAD_RATIO_MAX outliers: the Skarner_Pants denormal failure)
-- Outlier verts in an otherwise-good buffer are dropped from the count, not rejected wholesale.
function M._SmokeStream()
    local ok, err = ensureSetup()
    if not ok then return { setupErr = tostring(err) } end
    local ffi = S.ffi
    local keep = {}
    local function alloc(n) local b = ffi.new("uint8_t[?]", n); keep[#keep + 1] = b; return b end
    local function A(b) return tonumber(ffi.cast("uintptr_t", b)) end
    local function wf32(b, o, v) ffi.cast("float*", ffi.cast("uint8_t*", b) + o)[0] = v end
    local function wu32(b, o, v) ffi.cast("uint32_t*", ffi.cast("uint8_t*", b) + o)[0] = v end
    local function newJob(name, buf, n, idx)
        return { name = name, rec = { numVerts = n, posData = A(buf), idx = idx }, vi = 0,
            objParts = {}, binParts = {}, short = false, bad = 0, kept = 0,
            xset = {}, xdistinct = 0, diverse = false,
            stage = "pos", ii = 0, faceParts = {}, idxBin = {}, idxBad = false }
    end
    -- Drive a job to completion (several budgeted ticks become a single offline loop).
    local function run(job)
        local s, guard = "more", 0
        while s == "more" and guard < 10000 do s = streamStep(job); guard = guard + 1 end
        return s
    end
    local N = 200

    local good = alloc(N * 12)
    for i = 0, N - 1 do wf32(good, i * 12, i * 0.5); wf32(good, i * 12 + 4, i * 0.3); wf32(good, i * 12 + 8, i * 0.2) end
    local jg = newJob("good", good, N); local sg = run(jg)

    local uni = alloc(N * 12)
    for i = 0, N - 1 do wf32(uni, i * 12, 1.0); wf32(uni, i * 12 + 4, i * 0.3); wf32(uni, i * 12 + 8, i * 0.2) end
    local ju = newJob("uniform", uni, N); local su = run(ju)

    local gar = alloc(N * 12)
    for i = 0, N - 1 do
        local x = (i < 10) and 1.0e9 or (i * 0.5)      -- 10/200 = 5% outliers > 1%
        wf32(gar, i * 12, x); wf32(gar, i * 12 + 4, i * 0.3); wf32(gar, i * 12 + 8, i * 0.2)
    end
    local jr = newJob("garbage", gar, N); local sr = run(jr)

    -- Faces: good positions + a 300-index (100-triangle) uint32 buffer -> streamIndices writes 100 faces.
    local mb = alloc(N * 12)
    for i = 0, N - 1 do wf32(mb, i * 12, i * 0.5); wf32(mb, i * 12 + 4, i * 0.3); wf32(mb, i * 12 + 8, i * 0.2) end
    local idxBuf = alloc(300 * 4)
    for i = 0, 299 do wu32(idxBuf, i * 4, i % N) end
    local jm = newJob("mesh", mb, N, { data = A(idxBuf), num = 300, stride = 4 }); local sm = run(jm)

    return {
        goodStatus = sg, goodKept = jg.kept, goodBad = jg.bad,
        uniStatus = su, uniDistinct = ju.xdistinct,
        garStatus = sr, garBad = jr.bad,
        meshStatus = sm, meshFaces = #jm.faceParts, meshIdxBad = jm.idxBad,
        _keep = keep,
    }
end

function M.Start(loader, runtimeFixes, version, diag)
    if S.started then return not S.disabled end
    S.started = true
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.MeshDump then S.disabled = true; return false end
    S.version = tostring(version)
    S.budgetMs = math.max(2, tonumber(df.MeshBudgetMs) or 8)
    S.once = df.MeshOnce == true
    -- Wardrobe preview actors (ModelProbe K.WARD_CLASSES) + the player BP, so the costume preview
    -- character's live components are enumerated, not just the equipped player.
    S.previewClasses = type(df.MeshPreviewClasses) == "table" and df.MeshPreviewClasses
        or { "Character", "SkeletalMeshActor", "Pawn", "BP_LocalCharacter_C" }
    S.seen, S.capturedNames = {}, {}
    S.failCount, S.probed, S.probedCount, S.probeOverflow, S.hexDumps = {}, {}, 0, 0, 0
    S.addrDiags = {}
    S.qfailCount, S.rejects, S.geomDumps = {}, {}, 0

    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/mesh/"
        end
    end
    S.paths = importSafe("BlueprintPathsLibrary")
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then S.disabled = true; return false end
    pcall(writeFile, "mesh_load.txt", "[AbsruMeshDump] load budget_ms=" .. tostring(S.budgetMs)
        .. " once=" .. tostring(S.once) .. " dir=" .. tostring(S.dir) .. " at=" .. stampNow() .. "\n")
    pcall(arm, "start", true)
    return true
end

-- Re-scan trigger: the wardrobe draws costume previews only when open, so each panel open kicks a
-- fresh walk (new meshes loaded into memory). Already-captured meshes are skipped (S.seen / on disk).
function M.OnPanelOpen(component)
    if not S.started or S.disabled or S.done then return end
    if not S.armed then pcall(arm, "panel"); return end
    if S.phase == "idle" then
        S.phase = "scan"
        pcall(schedule, K.STEP_SEC, tick)
    end
end

M.State = S

return M
