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
    RESCAN_SEC = 20,          -- idle re-walk period (new costumes shown while playing); raised 5->20 so idle
                              -- passes are rarer and never contend with gameplay (perf, round 11)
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
    -- Round 13: the resolve chain used to return the FIRST CPU-valid buffer, so a far-LOD / wrong sub-object
    -- could win (visionary_Coat_004 read 456 verts one pass, 15830 the next -> unstable). Now every level
    -- ACCUMULATES and the MAX-NumVertices CPU-valid candidate wins (LOD0 is the most detailed), bounded by a
    -- hard wall-clock budget (the 17857ms freeze on SK_Sun_0 lived in these nested window scans).
    RESOLVE_BUDGET_MS = 300,  -- SAFETY ceiling for one mesh's whole resolve. Round 13 set this to 70ms AND
                              -- made the resolve accumulate across every rd/component/anchor without early
                              -- return, so a REAL costume kept scanning past the answer and tripped the cap ->
                              -- captured=0, every mesh "anchor=none" (round 14 regression). Round 14: the
                              -- outer levels early-return on the first CPU-valid resolve again (round-12
                              -- behaviour, fast), so this cap bites ONLY a genuinely no-heap object (SK_Sun_0)
                              -- whose scans find nothing -- capping it at ~300ms instead of the 17857ms freeze.
    MAX_LODPICK = 8,          -- meshes whose full LOD enumeration is logged to mesh_lodpick_*.txt
    STABILITY_FRAC = 0.05,    -- re-read the chosen bbox; diag divergence above this => partial read, DEFER
    MAX_PICKS = 64,           -- cap candidate rows collected per mesh for mesh_lodpick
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
    IDX_MIN_FRAC = 0.25,      -- index count may be as low as this * NumVertices (round 12: sparse/low-poly
                              --   meshes can have fewer indices than verts; round 11's minNum=N rejected them)
    IDX_OBJ_WINDOW = 0x40,    -- bytes scanned inside a pointed-to index object for its {Data,Num} pair
    IDX_SAMPLE = 96,          -- indices sampled across the buffer to validate (all must be < NumVertices)
    IDX_SPAN_FRAC = 0.5,      -- max sampled index must reach this fraction of N (a real buffer spans verts)
    IDX_DENSITY = 3.5,        -- preferred index/vertex ratio (~3-4) when several slots pass structural checks
    IDX_DEREF_LEVELS = 1,     -- deref depth tried when the index TArray sits behind a container ptr (round 11)
    IDX_RUN_CAP = 2048,       -- max consecutive in-range uint16 counted for the mesh_idx_* probe (round 11)
    -- Round 12: locate Data by its in-range RUN (self-evident from memory), reconcile the count from the
    -- Num field trying BOTH count- and byte-interpretations (FRawStaticIndexBuffer16or32 stores a
    -- TArray<uint8>, so Num is BYTES = indices * DataTypeSize), validated against the real buffer boundary.
    IDX_SCREEN_CAP = 48,      -- cheap screen: in-range indices read before a pointer is deemed promising
    IDX_SCREEN_MIN = 24,      -- a pointer whose leading in-range run reaches this is a real-buffer candidate
    IDX_BUDGET_MS = 45,       -- HARD wall-clock cap for one mesh's index hunt; over budget => stop (Bug 3,
                              --   round 11 blocked the thread 20127ms on SK_Sun_0 with the deref sweep)
    IDX_MEASURE_CHUNK = 4096, -- reads between budget checks while measuring a run (round 12)
    MAX_NUMWHY = 6,           -- meshes whose index Num reconciliation is logged to mesh_numwhy_*.txt (Bug 1)
    MAX_BIND = 24,            -- component->mesh->lod0 bindings logged to mesh_bind.txt (Bug 2)
    READ_IDX = 8192,          -- indices per RPM while streaming faces
    MAX_GEOM = 3,             -- meshes whose lod0 geometry-buffer calibration is dumped (mesh_geom_*.txt)
    GEOM_PEEK = 16,           -- bytes peeked at each heap pointer in the calibration dump
    -- Round-7 UV0 (texture/colour) + normals (from packed tangents). Both are per-vertex buffers with
    -- exactly NumVertices entries, so OBJ index i -> v/vt/vn (i+1) stay 1:1 with positions and faces.
    -- Both detectors SELF-VALIDATE (UV: sane range; normal: ~unit length after decode) and are OPTIONAL:
    -- if not confidently found, positions+faces are still written unchanged (never emit garbage vt/vn).
    UV_SAMPLE = 64,           -- vertices sampled to validate a UV buffer
    UV_HARD = 1.0e4,          -- a sample with |u| or |v| above this => garbage, reject the buffer
    UV_CORE = 4.0,            -- UVs cluster in [-UV_CORE,UV_CORE]; positions (cm) spill past it => excluded
    UV_CORE_FRAC = 0.70,      -- >= this fraction of samples must land in the UV core
    UV_DISTINCT = 8,          -- distinct U values required (rejects a constant/zero buffer)
    UV_STRIDE_FULL = 8,       -- 1-channel full-precision UV (2x float32)
    UV_STRIDE_HALF = 4,       -- 1-channel half-precision UV (2x float16)
    READ_UV = 4096,           -- UV elements per RPM while streaming
    NRM_SAMPLE = 64,          -- vertices sampled to validate a tangent buffer
    NRM_UNIT_LO = 0.5,        -- decoded TangentZ length must land in [LO,HI] to accept the stride/decode
    NRM_UNIT_HI = 1.6,
    NRM_UNIT_FRAC = 0.75,     -- >= this fraction of sampled normals must be ~unit length
    NRM_STRIDE_8 = 8,         -- 2x FPackedNormal (uint8 RGBA); TangentZ at +4
    NRM_STRIDE_16 = 16,       -- 2x FPackedRGBA16N (int16);     TangentZ at +8
    READ_NRM = 4096,          -- tangent elements per RPM while streaming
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

-- LIVE page-safety gate (Round 8, BugR8-crash). Before ANY read of a scan-derived pointer we VirtualQuery
-- the target: every page in [addr, addr+len) must be MEM_COMMIT, readable, and NOT PAGE_GUARD/PAGE_NOACCESS.
-- Reason: ReadProcessMemory probing a PAGE_GUARD page in our OWN process consumes the guard and raises
-- STATUS_GUARD_PAGE_VIOLATION -> native access violation that crashes the game (round-7 regression after the
-- inHeap gate was dropped). A committed-readable VQ region contains no guard pages, so reads inside it are
-- safe. A tiny single-region cache keeps sequential streaming cheap. Falls back to RPM-only if VQ is absent.
local function pageSafe(addr, len)
    if addr == nil or len == nil or len <= 0 then return false end
    local endA = addr + len
    if S.pgOk and addr >= S.pgBase and endA <= S.pgEnd then return true end
    local k32 = S.k32
    if k32 == nil then return true end                         -- VQ unavailable: let RPM gate it
    local ffi, mbi, msz, band = S.ffi, S.mbi, S.mbiSize, S.band
    local a = addr
    while a < endA do
        if k32.VirtualQuery(ffi.cast("const void*", a), mbi, msz) == 0 then return false end
        if mbi.State ~= K.MEM_COMMIT then return false end
        local protect = mbi.Protect
        if band(protect, K.PAGE_GUARD) ~= 0 or band(protect, K.READABLE_BITS) == 0 then return false end
        local base = tonumber(ffi.cast("uintptr_t", mbi.BaseAddress))
        local regEnd = base + tonumber(mbi.RegionSize)
        if base == nil or regEnd <= a then return false end
        if a == addr then S.pgBase, S.pgEnd, S.pgOk = base, regEnd, true end  -- cache the first region
        a = regEnd
    end
    return true
end

local function readMem(addr, len)
    if len > S.bufCap then len = S.bufCap end
    if not pageSafe(addr, len) then return false end
    local ok = S.rpm(S.proc, S.ffi.cast("const void*", addr), S.ffi.cast("void*", S.buf), len, S.readN)
    return ok ~= 0 and tonumber(S.readN[0]) == len
end

local function readChunk(addr, want)
    if want > S.scanCap then want = S.scanCap end
    if not pageSafe(addr, want) then return 0 end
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

-- IEEE754 binary16 (half) -> Lua number. Used for half-precision UVs (FVector2DHalf). nil on inf/NaN.
local function halfToFloat(h)
    if h == nil then return nil end
    local sign = (h >= 0x8000) and -1.0 or 1.0
    local exp = floor(h / 1024) % 32          -- bits 10..14
    local man = h % 1024                      -- bits 0..9
    if exp == 0 then
        if man == 0 then return 0.0 end
        return sign * man * (2 ^ -24)         -- subnormal
    elseif exp == 31 then
        return nil                            -- inf/NaN -> treat as unreadable
    end
    return sign * (1.0 + man / 1024) * (2 ^ (exp - 15))
end

-- One UV0 pair at vertex vi. full => 2x float32 (stride 8); else 2x float16 (stride 4). nil on bad read.
local function readUVPair(data, vi, stride, full)
    local base = data + vi * stride
    if full then
        return readF32At(base), readF32At(base + 4)
    end
    local hu, hv = readU16At(base), readU16At(base + 2)
    return halfToFloat(hu), halfToFloat(hv)
end

-- Decoded TangentZ (normal) at vertex vi. stride8 => 2x FPackedNormal(uint8), TangentZ at +4, each
-- component b -> b/127.5-1. stride16 => 2x FPackedRGBA16N(int16), TangentZ at +8, each s16/32767.
-- Returns nx,ny,nz (not normalised) or nil on a bad read.
local function readNormal(data, vi, stride)
    local base = data + vi * stride
    if stride == K.NRM_STRIDE_8 then
        if not readMem(base + 4, 4) then return nil end
        local b = S.ffi.cast("uint8_t*", S.buf)
        return tonumber(b[0]) / 127.5 - 1.0, tonumber(b[1]) / 127.5 - 1.0, tonumber(b[2]) / 127.5 - 1.0
    else
        if not readMem(base + 8, 8) then return nil end
        local s = S.ffi.cast("int16_t*", S.buf)
        return tonumber(s[0]) / 32767.0, tonumber(s[1]) / 32767.0, tonumber(s[2]) / 32767.0
    end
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

-- Round 13: bounding-box diagonal over vertices spread ACROSS the whole buffer (not just the first 48).
-- sampleVerts reads the first 48 verts, which for a hair/costume can all sit in one small region (the
-- Azk_Hair_002 "20244 verts but 1.7cm" symptom) and misses a partially-resident tail. Stepping across the
-- buffer gives the true extent (~character height for a full mesh) and, read twice, exposes a buffer still
-- streaming in from the GPU (the diagonal jumps between reads). Returns diag (cm) or nil if any sample is
-- unreadable/insane. Cheaper than a full stream; used only to vet the already-chosen winner.
local function spreadDiag(dataPtr, n)
    if not ptrOk(dataPtr) or n < 2 then return nil end
    local take = math.min(n, K.VERT_SAMPLE)
    local step = math.max(1, floor(n / take))
    local minx, miny, minz = math.huge, math.huge, math.huge
    local maxx, maxy, maxz = -math.huge, -math.huge, -math.huge
    local read = 0
    local i = 0
    while i < n and read < take do
        local base = dataPtr + i * K.POS_STRIDE
        local x = readF32At(base)
        local y = readF32At(base + 4)
        local z = readF32At(base + 8)
        if x == nil or y == nil or z == nil then return nil end
        if math.abs(x) > K.COORD_MAX or math.abs(y) > K.COORD_MAX or math.abs(z) > K.COORD_MAX then return nil end
        if x < minx then minx = x end
        if y < miny then miny = y end
        if z < minz then minz = z end
        if x > maxx then maxx = x end
        if y > maxy then maxy = y end
        if z > maxz then maxz = z end
        read = read + 1
        i = i + step
    end
    if read < 2 then return nil end
    local dx, dy, dz = maxx - minx, maxy - miny, maxz - minz
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- Vet the chosen position buffer for stability: read the spread diagonal twice; if it diverges by more than
-- STABILITY_FRAC the buffer is still streaming (partial RPM) -> the mesh must be DEFERRED, not written as
-- garbage. Returns stable(bool), d1, d2. (round 13)
local function stableRead(dataPtr, n)
    local d1 = spreadDiag(dataPtr, n)
    local d2 = spreadDiag(dataPtr, n)
    if d1 == nil or d2 == nil then return false, d1, d2 end
    local hi = math.max(d1, d2)
    if hi <= 0 then return true, d1, d2 end
    return (math.abs(d1 - d2) / hi) <= K.STABILITY_FRAC, d1, d2
end

local osclock = os.clock  -- round 13: used by findPositionBuffer/resolve chain anti-freeze + findIndexBuffer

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
local function findPositionBuffer(lod0, deadline)
    local best, gpu = nil, nil
    local gpuNullMax = 0   -- round 13: largest-N candidate whose Data is genuinely NULL (GPU-resident LOD)
    local cands = {}
    local o = 16  -- skip RenderSections TArray; the two pointers sit before the stride word
    while o <= K.LOD_WINDOW do
        if deadline ~= nil and osclock() > deadline then break end  -- round 13: anti-freeze wall-clock cap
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
                        -- genuinely-null Data (stripped CPU shadow) at this many verts: a real bigger LOD may
                        -- be GPU-resident now. A non-null-but-unreadable pointer does NOT count (likely garbage).
                        if not ptrOk(dataPtr) and n > gpuNullMax then gpuNullMax = n end
                    end
                end
                if #cands < K.MAX_CANDS then cands[#cands + 1] = cand end
            end
        end
        o = o + 4
    end
    local rec = best or gpu
    if rec ~= nil then
        rec.cands = cands
        -- round 13: carry the largest genuinely-null-Data vertex count seen at THIS lod (even when we return
        -- the smaller CPU buffer), so the top can decide to DEFER rather than write a far/smaller CPU LOD when
        -- a bigger GPU-resident LOD exists. A non-null-but-unreadable pointer is excluded (likely garbage).
        rec.gpuNullMaxN = gpuNullMax
    end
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

-- Count consecutive in-range indices starting at `data`, decoded at `stride` (2=uint16, 4=uint32), up to
-- `cap`. This is the self-evident boundary of an index buffer: a real triangle list is a solid run of
-- values all < NumVertices, and stops (out-of-range value or unmapped page) right after the last index.
-- Every read is pageSafe. (round 12)
local function idxRunStride(data, numVerts, stride, cap)
    local n = 0
    while n < cap do
        local addr = data + n * stride
        local v = (stride == 2) and readU16At(addr) or readU32At(addr)
        if v == nil or v >= numVerts then break end
        n = n + 1
    end
    return n
end

-- Reconcile the index COUNT for a buffer whose in-range run measured `runLen`. The TArray Num field
-- (rawNum) read next to Data may be a COUNT (number of indices) OR, because FRawStaticIndexBuffer16or32
-- holds a TArray<uint8> IndexStorage, a BYTE count (= indices * DataTypeSize). Round 11 assumed COUNT and
-- demanded Num%3==0, so costumes whose field is a byte count (e.g. MysteryPryer_Coat +0x4B8 low32=14032,
-- not %3) got f=0. Here we try BOTH interpretations, keep those in [minNum,maxNum] that fit inside the
-- measured boundary (N <= runLen), prefer a whole-triangle multiple of 3 then the larger count, and fall
-- back to the raw run (floored to a whole triangle) when neither field value fits. Returns num, from
-- ("count"|"bytes"|"run") or nil. Num%3==0 is a PREFERENCE now, never a gate. (round 12)
local function reconcileIdxCount(rawNum, stride, runLen, numVerts)
    local minNum = math.max(3, floor(numVerts * K.IDX_MIN_FRAC))
    local maxNum = numVerts * K.IDX_MAX_RATIO
    local bestN, bestFrom = nil, nil
    local function offer(N, from)
        if N == nil or N < minNum or N > maxNum or N > runLen then return end
        if bestN == nil then bestN, bestFrom = N, from; return end
        local a3, b3 = (N % 3 == 0), (bestN % 3 == 0)
        if a3 ~= b3 then
            if a3 then bestN, bestFrom = N, from end
        elseif N > bestN then
            bestN, bestFrom = N, from
        end
    end
    if rawNum ~= nil then
        offer(rawNum, "count")
        offer(floor(rawNum / stride), "bytes")
    end
    if bestN == nil and runLen >= minNum then
        local r = math.min(runLen, maxNum)
        r = r - (r % 3)
        if r >= minNum then bestN, bestFrom = r, "run" end
    end
    return bestN, bestFrom
end

-- Hunt the FSkeletalMeshLODRenderData (lod0) for the triangle index buffer. Returns
-- { data, num, stride, base, rawNum, runLen, from, kind, timedOut } or nil. Optional `diag` collects every
-- promising candidate (diag.cands) + diag.timedOut for mesh_numwhy_*.txt.
--
-- History: round 9 required a monotonic 0,1,2,3 signature (too strict); round 10 scanned inline TArrays on
-- direct lod0 slots only (missed the deref costume layout); round 11 added the deref path but still read Num
-- blindly at base+8 and gated on Num%3==0, so 86/89 costumes wrote f=0 -- their Num field is a BYTE count
-- (not %3) and the real Data sits one slot over.
--
-- Round 12 locates Data by its CONTENT (a long in-range run) instead of trusting a nearby Num field, then
-- derives the count by reconciling that field (count OR bytes) against the measured boundary:
--   * stride = uint16 for NumVertices<=65536 else uint32 (UE rule).
--   * cheap SCREEN every lod0 pointer (inline) and every pointer one deref in (costume container): a real
--     buffer's first IDX_SCREEN_MIN indices are all < NumVertices; garbage fails in 1-2 reads.
--   * for a promising pointer, measure the full run (budget-bounded) and reconcileIdxCount.
--   * validateIndices confirms the chosen (data,num,stride) spans the mesh with >=8 distinct values.
-- The candidate with the LONGEST validated run wins (the real face buffer, not a short decoy). A HARD
-- IDX_BUDGET_MS wall-clock cap bounds the whole hunt (Bug 3: round 11 blocked 20127ms on one mesh).
local function findIndexBuffer(lod0, numVerts, diag)
    if numVerts < 3 then return nil end
    local stride = (numVerts > 65535) and 4 or 2
    local maxNum = numVerts * K.IDX_MAX_RATIO
    local measureCap = maxNum + 64
    local deadline = osclock() + K.IDX_BUDGET_MS / 1000
    local best, timedOut = nil, false
    local function consider(base, kind, srcOff)
        if timedOut then return end
        local data = readPtrAt(base)
        if not ptrOk(data) then return end
        if idxRunStride(data, numVerts, stride, K.IDX_SCREEN_CAP) < K.IDX_SCREEN_MIN then return end
        if osclock() > deadline then timedOut = true; return end  -- never START a measure past budget
        -- promising: measure the full in-range boundary (budget-bounded), then reconcile the count
        local runLen = 0
        while runLen < measureCap do
            local chunk = math.min(K.IDX_MEASURE_CHUNK, measureCap - runLen)
            local r = idxRunStride(data + runLen * stride, numVerts, stride, chunk)
            runLen = runLen + r
            if r < chunk then break end
            if osclock() > deadline then timedOut = true; break end
        end
        local rawNum = readU32At(base + 8)
        local rawMax = readU32At(base + 12)
        local num, from = reconcileIdxCount(rawNum, stride, runLen, numVerts)
        local accepted = num ~= nil and validateIndices(data, num, stride, numVerts)
        if diag ~= nil and #diag.cands < K.MAX_CANDS then
            diag.cands[#diag.cands + 1] = {
                kind = kind, srcOff = srcOff, base = base, data = data, stride = stride,
                runLen = runLen, rawNum = rawNum, rawMax = rawMax, num = num, from = from,
                accepted = accepted,
                why = accepted and "ACCEPTED"
                    or (num == nil and "no count fit boundary"
                        or "validateIndices rejected (span/distinct/range)"),
            }
        end
        if accepted and (best == nil or runLen > best.runLen) then
            best = { data = data, num = num, stride = stride, base = base,
                     rawNum = rawNum, runLen = runLen, from = from, kind = kind }
        end
    end
    -- INLINE: TArray embedded directly in lod0 (the readable direct copy, e.g. Spectator +0x490).
    local o = 0
    while o <= K.LOD_WINDOW and not timedOut do
        if osclock() > deadline then timedOut = true; break end
        consider(lod0 + o, "inline", o)
        o = o + 4
    end
    -- DEREF: each lod0 ptr-slot -> container holding the TArray (costume layout: one deref).
    o = 0
    while o <= K.LOD_WINDOW and not timedOut do
        if osclock() > deadline then timedOut = true; break end
        local slot = readPtrAt(lod0 + o)
        if ptrOk(slot) then
            local q = 0
            while q <= K.IDX_OBJ_WINDOW and not timedOut do
                consider(slot + q, "deref", o)
                q = q + 4
            end
        end
        o = o + 4
    end
    if diag ~= nil then diag.timedOut = timedOut; diag.stride = stride end
    if best ~= nil then best.timedOut = timedOut end
    return best
end

-- Validate a candidate UV0 buffer: sample across it, decode as (full ? float32 : float16) pairs, require
-- sane finite values, most in the UV core [-UV_CORE,UV_CORE] (positions in cm spill past it), and enough
-- distinct U (rejects a constant/zero buffer). Returns true/false. Self-validating => no offset hardcode.
local function validateUV(data, numVerts, stride, full)
    local samples = math.min(numVerts, K.UV_SAMPLE)
    local step = math.max(1, floor(numVerts / samples))
    local reads, core, nd = 0, 0, 0
    local dist = {}
    local i = 0
    while i < numVerts do
        local u, v = readUVPair(data, i, stride, full)
        if u == nil or v == nil then return false end        -- tail not resident / inf / NaN
        if u > K.UV_HARD or u < -K.UV_HARD or v > K.UV_HARD or v < -K.UV_HARD then return false end
        if u >= -K.UV_CORE and u <= K.UV_CORE and v >= -K.UV_CORE and v <= K.UV_CORE then core = core + 1 end
        local key = format("%.3f", u)
        if not dist[key] then dist[key] = true; nd = nd + 1 end
        reads = reads + 1
        i = i + step
    end
    if reads < 8 then return false end
    if core < floor(reads * K.UV_CORE_FRAC) then return false end   -- too few in core => positions/garbage
    if nd < K.UV_DISTINCT then return false end                     -- constant buffer
    return true
end

-- Hunt the FStaticMeshVertexBuffer TexCoord data for UV0. Scan every heap pointer in lod0 (excluding the
-- position buffer), and accept the first that validates as full-precision (stride 8) or half (stride 4),
-- 1 UV channel. Returns { data, stride, full } or nil. 1-channel assumption: if a mesh uses >1 UV set the
-- stride is a multiple and UVs would misalign -- that is reported (garbled texture) for a stride fix, but
-- positions+faces are unaffected. inHeap is NOT required (same post-snapshot reason as the index buffer).
local function findUVBuffer(lod0, numVerts, posData)
    if numVerts < 8 then return nil end
    local o = 0
    while o <= K.LOD_WINDOW do
        local data = readPtrAt(lod0 + o)
        if ptrOk(data) and data ~= posData then
            if validateUV(data, numVerts, K.UV_STRIDE_FULL, true) then
                return { data = data, stride = K.UV_STRIDE_FULL, full = true }
            end
            if validateUV(data, numVerts, K.UV_STRIDE_HALF, false) then
                return { data = data, stride = K.UV_STRIDE_HALF, full = false }
            end
        end
        o = o + 4
    end
    return nil
end

-- Validate a candidate tangent buffer by decoding TangentZ and checking it is ~unit length. If the stride
-- or packing is wrong the decoded vector is not unit => rejected, so this self-validates the decode.
local function validateTangent(data, numVerts, stride)
    local samples = math.min(numVerts, K.NRM_SAMPLE)
    local step = math.max(1, floor(numVerts / samples))
    local reads, unit = 0, 0
    local i = 0
    while i < numVerts do
        local nx, ny, nz = readNormal(data, i, stride)
        if nx == nil then return false end
        local len = math.sqrt(nx * nx + ny * ny + nz * nz)
        if len >= K.NRM_UNIT_LO and len <= K.NRM_UNIT_HI then unit = unit + 1 end
        reads = reads + 1
        i = i + step
    end
    if reads < 8 then return false end
    return unit >= floor(reads * K.NRM_UNIT_FRAC)
end

-- Hunt the FStaticMeshVertexBuffer tangent data (2x FPackedNormal per vertex). TangentZ is the normal.
-- Returns { data, stride } (8=uint8 packing, 16=int16 high precision) or nil. Self-validating by unit
-- length => low risk: a wrong buffer/stride fails the length band and is skipped (no vn emitted).
local function findTangentBuffer(lod0, numVerts, posData, uvData)
    if numVerts < 8 then return nil end
    local o = 0
    while o <= K.LOD_WINDOW do
        local data = readPtrAt(lod0 + o)
        if ptrOk(data) and data ~= posData and data ~= uvData then
            if validateTangent(data, numVerts, K.NRM_STRIDE_8) then
                return { data = data, stride = K.NRM_STRIDE_8 }
            end
            if validateTangent(data, numVerts, K.NRM_STRIDE_16) then
                return { data = data, stride = K.NRM_STRIDE_16 }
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
local function dumpGeomCalib(name, lod0, numVerts, idx, uv, nrm)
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
    lines[#lines + 1] = uv ~= nil
        and format("UV0 FOUND: Data=0x%X stride=%d (%s)", uv.data, uv.stride, uv.full and "float32x2" or "half16x2")
        or "UV0: NOT found (see float-pair candidates below; may be >1 channel / different stride)"
    lines[#lines + 1] = nrm ~= nil
        and format("tangents FOUND: Data=0x%X stride=%d (TangentZ -> normal)", nrm.data, nrm.stride)
        or "tangents: NOT found (packed-normal candidates may need a different stride/packing)"
    lines[#lines + 1] = "-- lod0 words (offset : u32 : note) --"
    local o = 0
    while o <= K.LOD_WINDOW do
        local w = readU32At(lod0 + o)
        local note = ""
        if w == numVerts then note = "== NumVertices (vertex-buffer count anchor)" end
        local p = readPtrAt(lod0 + o)
        -- Show any pointer that is safely readable, not only inHeap ones: a GPU buffer committed AFTER
        -- setup (e.g. an index buffer at +0x4A0) fails the stale inHeap snapshot but reads fine, and we
        -- want its signature visible in the calibration. pageSafe guards the peek against an AV. (round 9)
        if ptrOk(p) and (inHeap(p) or pageSafe(p, K.GEOM_PEEK)) then
            local peek = {}
            if readMem(p, K.GEOM_PEEK) then
                for b = 0, K.GEOM_PEEK - 1 do
                    peek[#peek + 1] = format("%02X", tonumber(S.ffi.cast("uint8_t*", S.buf)[b]))
                end
            end
            local f0 = readF32At(p)
            local f1 = readF32At(p + 4)
            local tag = ""
            if idx ~= nil and p == idx.data then tag = "[INDEX] "
            elseif uv ~= nil and p == uv.data then tag = "[UV0] "
            elseif nrm ~= nil and p == nrm.data then tag = "[TangentZ/normals] " end
            note = format("%sptr=0x%X heap peek=[%s] f=(%s,%s) %s", tag, p,
                table.concat(peek, " "), tostring(f0), tostring(f1), note)
        end
        if note ~= "" then
            lines[#lines + 1] = format("  +0x%03X : %-10s : %s", o, tostring(w), note)
        end
        o = o + 4
    end
    pcall(writeFile, "mesh_geom_" .. safeName(name) .. ".txt",
        "[AbsruMeshDump] geometry-buffer calibration (index/UV/tangents decoded; skin-weights TBD)  at="
        .. stampNow() .. "\n" .. tostring(name) .. "\n\n" .. table.concat(lines, "\n") .. "\n")
end

-- Count how many consecutive uint16 from addr read back < numVerts (an "index-like run"). A real index
-- Data has a run in the hundreds/thousands; a random pointer target stops at 0-1. Capped by IDX_RUN_CAP so
-- the probe can never spin the thread. Every read is pageSafe. (round 11 diagnostic)
local function idxRun(addr, numVerts)
    local n = 0
    while n < K.IDX_RUN_CAP do
        local v = readU16At(addr + n * 2)
        if v == nil or v >= numVerts then break end
        n = n + 1
    end
    return n
end

-- Round-11 index-buffer probe (ALWAYS written for the first MAX_GEOM meshes, even when findIndexBuffer
-- succeeded). Hex-dumps the two lod0 zones where the index container usually sits (+0x440..+0x540 and
-- +0x680..+0x780). For each 8-byte word prints: offset, value, and -- if it looks like a heap pointer --
-- a 16-byte peek of the target plus idxrun (length of its leading in-range-uint16 run), and the same for
-- ONE deref of it. A word whose target (direct OR deref) has a long idxrun is the index Data -- this
-- localises the buffer precisely even if findIndexBuffer missed, so the exact offset can be read off.
local function dumpIdxProbe(name, lod0, numVerts)
    S.idxDumps = S.idxDumps or 0
    if S.idxDumps >= K.MAX_GEOM then return end
    S.idxDumps = S.idxDumps + 1
    local function peekHex(addr)
        if not readMem(addr, 16) then return "unmapped" end
        local t = {}
        for b = 0, 15 do t[#t + 1] = format("%02X", tonumber(S.ffi.cast("uint8_t*", S.buf)[b])) end
        return table.concat(t, " ")
    end
    local lines = { format("lod0=0x%X  NumVertices=%d  (idxrun capped at %d)", lod0, numVerts, K.IDX_RUN_CAP) }
    local zones = { { 0x440, 0x540 }, { 0x680, 0x780 } }
    for _, z in ipairs(zones) do
        lines[#lines + 1] = format("-- zone +0x%03X..+0x%03X --", z[1], z[2])
        local o = z[1]
        while o <= z[2] do
            local w = readPtrAt(lod0 + o)
            local line = format("  +0x%03X : 0x%014X", o, w or 0)
            if ptrOk(w) and pageSafe(w, 16) then
                line = line .. format("  peek=[%s] idxrun=%d", peekHex(w), idxRun(w, numVerts))
                local d = readPtrAt(w)
                if ptrOk(d) and pageSafe(d, 16) then
                    line = line .. format("  | deref=0x%X peek=[%s] idxrun=%d", d, peekHex(d), idxRun(d, numVerts))
                end
            end
            lines[#lines + 1] = line
            o = o + 8
        end
    end
    pcall(writeFile, "mesh_idx_" .. safeName(name) .. ".txt",
        "[AbsruMeshDump] index-buffer probe  at=" .. stampNow() .. "\n"
        .. tostring(name) .. "\n\n" .. table.concat(lines, "\n") .. "\n")
end

-- Round-12 Bug-1 diagnostic: ground truth for the "Num is a byte count, not an index count" hypothesis.
-- `diag` is what findIndexBuffer filled (diag.cands, diag.stride, diag.timedOut) for THIS mesh. For every
-- promising Data pointer it logs where Data was read (inline lod0 slot OR one deref of slot +0xNNN), the
-- measured in-range run (the real buffer boundary), the raw Num/Max fields read at base+8/+0xC, and what
-- each interpretation (as-count vs as-bytes/stride) yields -- plus which was chosen and why each was or was
-- not accepted. Written for the first MAX_NUMWHY meshes (both f>0 and f=0) so the arithmetic can be settled
-- from LIVE memory rather than guessed. (round 12)
local function dumpNumWhy(name, lod0, numVerts, diag, chosen)
    S.numWhy = S.numWhy or 0
    if S.numWhy >= K.MAX_NUMWHY then return end
    S.numWhy = S.numWhy + 1
    local st = diag.stride or ((numVerts > 65535) and 4 or 2)
    local minNum = math.max(3, floor(numVerts * K.IDX_MIN_FRAC))
    local maxNum = numVerts * K.IDX_MAX_RATIO
    local lines = {
        format("lod0=0x%X  NumVertices=%d  stride=%d(uint%d)  minNum=%d maxNum=%d  budgetTimedOut=%s",
            lod0, numVerts, st, st * 8, minNum, maxNum, tostring(diag.timedOut)),
        format("DataTypeSize guess=%d (UE: uint16 when N<=65536, else uint32)", st),
        chosen ~= nil
            and format("CHOSEN: Data=0x%X num=%d from=%s runLen=%d kind=%s (base=0x%X rawNum=%s)",
                chosen.data, chosen.num, tostring(chosen.from), chosen.runLen, tostring(chosen.kind),
                chosen.base, tostring(chosen.rawNum))
            or "CHOSEN: (none -- no candidate accepted)",
        "",
        "promising Data pointers (passed the in-range screen):",
    }
    if #diag.cands == 0 then
        lines[#lines + 1] = "  (none -- no pointer's leading run reached IDX_SCREEN_MIN)"
    end
    for _, c in ipairs(diag.cands) do
        local asCount = c.rawNum
        local asBytes = c.rawNum and floor(c.rawNum / c.stride) or nil
        lines[#lines + 1] = format(
            "  %-6s src=+0x%03X base=0x%X Data=0x%X runLen=%d  rawNum=%s(0x%s) rawMax=%s",
            c.kind, c.srcOff or 0, c.base, c.data, c.runLen,
            tostring(c.rawNum), c.rawNum and format("%X", c.rawNum) or "?", tostring(c.rawMax))
        lines[#lines + 1] = format(
            "         as-count=%s%s  as-bytes(/%d)=%s%s  -> chosen num=%s from=%s  [%s]",
            tostring(asCount),
            (asCount and (asCount >= minNum and asCount <= maxNum and asCount <= c.runLen) and " FITS" or " no"),
            c.stride, tostring(asBytes),
            (asBytes and (asBytes >= minNum and asBytes <= maxNum and asBytes <= c.runLen) and " FITS" or " no"),
            tostring(c.num), tostring(c.from), tostring(c.why))
    end
    pcall(writeFile, "mesh_numwhy_" .. safeName(name) .. ".txt",
        "[AbsruMeshDump] index-count reconciliation (Bug 1)  at=" .. stampNow() .. "\n"
        .. tostring(name) .. "\n\n" .. table.concat(lines, "\n") .. "\n")
end

-- Round-12 Bug-2 diagnostic: the costume name <-> geometry binding. SouthCat_Coat dumped a HEAD (15x18x24
-- cm), so a component's NAME is landing on a neighbour's lod0. Logs componentName -> meshName(entry) ->
-- resolved anchor/how -> lod0 -> NumVertices + bbox so a name that slid onto the wrong component/head is
-- visible. Appended (capped) to mesh_bind.txt. (round 12)
local function dumpBind(entry, rec)
    S.bindLines = S.bindLines or {}
    if #S.bindLines >= K.MAX_BIND then return end
    local compName = "?"
    pcall(function() if entry.comp ~= nil then compName = tostring(objectName(entry.comp)) end end)
    local line
    if rec == nil or rec.lod0 == nil then
        line = format("%-32s comp=%-28s -> NOT resolved", tostring(entry.name), compName)
    else
        line = format("%-32s comp=%-28s how=%-18s lod0=0x%X NumVerts=%s bboxDiag=%s%s",
            tostring(entry.name), compName, tostring(rec.anchorHow),
            rec.lod0, tostring(rec.numVerts),
            rec.bbox and format("%.1f", rec.bbox.diag) or "n/a",
            rec.isDiag and " [DIAG]" or (rec.dataNull and " [GPU-only]" or ""))
    end
    S.bindLines[#S.bindLines + 1] = line
    pcall(writeFile, "mesh_bind.txt",
        "[AbsruMeshDump] name<->geometry binding (Bug 2)  at=" .. stampNow() .. "\n"
        .. "columns: meshName  componentName  resolved-how  lod0  NumVertices  bboxDiag(cm)\n"
        .. "a tiny bboxDiag or a NumVerts that matches a different component => name slid onto the wrong mesh\n\n"
        .. table.concat(S.bindLines, "\n") .. "\n")
end

-- Round 13 resolve selection. The old chain returned the FIRST CPU-valid buffer at every level, so a
-- far LOD or a wrong sub-object could win and the same costume could resolve to 456 verts one pass and
-- 15830 the next. Now every level ACCUMULATES and the MAX-NumVertices candidate wins. recRank orders
-- CPU(2) > GPU-only(1) > diagnostic(0); within one rank, more vertices wins (LOD0 is the most detailed).
-- mergeRec carries the larger gpuNullMaxN across sibling scopes so the top can tell when a bigger
-- genuinely-GPU-resident LOD exists (=> defer rather than write a truncated CPU LOD).
local function recRank(r)
    if r == nil then return -1 end
    if r.isDiag then return 0 end
    if r.dataNull then return 1 end
    return 2
end

-- A real CPU-resident position buffer (the answer we want to stream). Round 14: the outer resolve levels
-- early-return the moment one appears, so a real costume resolves as fast as in round 12.
local function isCPU(r) return r ~= nil and not r.isDiag and not r.dataNull end

local function mergeRec(best, cand)
    if cand == nil then return best end
    if best == nil then
        cand.gpuNullMaxN = cand.gpuNullMaxN or 0
        return cand
    end
    local sub = math.max(best.gpuNullMaxN or 0, cand.gpuNullMaxN or 0)
    local rk, rc = recRank(best), recRank(cand)
    local keep
    if rc ~= rk then
        keep = (rc > rk) and cand or best
    elseif (cand.numVerts or 0) > (best.numVerts or 0) then
        keep = cand
    else
        keep = best
    end
    keep.gpuNullMaxN = sub
    return keep
end

-- Shared resolve context: a single wall-clock deadline for the WHOLE mesh resolve (the 17857ms freeze on
-- SK_Sun_0 lived in the nested window scans) plus a picks[] log of every LOD examined for mesh_lodpick.
local function newResolveCtx()
    return { deadline = osclock() + K.RESOLVE_BUDGET_MS / 1000, picks = {}, budgetHit = false }
end

local function ctxTimedOut(ctx)
    if osclock() > ctx.deadline then ctx.budgetHit = true; return true end
    return false
end

-- Given a candidate FSkeletalMeshRenderData pointer, read LODRenderData (TArray) at some offset in its
-- first RD_WINDOW bytes and examine EVERY LOD element (not just element[0]), keeping the best position
-- buffer by recRank/NumVertices. Each examined LOD is logged to ctx.picks. Returns the best resolved
-- record augmented with rdOff/lodCount/lod0/lodIndex, or a calibration diagnostic, or nil.
local function resolveRenderData(rd, ctx)
    ctx = ctx or newResolveCtx()
    local best, diag = nil, nil
    local o = 0
    while o <= K.RD_WINDOW do
        if ctxTimedOut(ctx) then break end
        local dataArr = readPtrAt(rd + o)
        local num = readU32At(rd + o + 8)
        local maxN = readU32At(rd + o + 12)
        if ptrOk(dataArr) and num ~= nil and num >= 1 and num <= K.MAX_LODS
            and maxN ~= nil and maxN >= num and maxN <= K.MAX_LODS + 4 then
            for li = 0, num - 1 do
                if ctxTimedOut(ctx) then break end
                local lod = readPtrAt(dataArr + li * 8)   -- TIndirectArray stores T* elements
                if ptrOk(lod) then
                    local rec, cands = findPositionBuffer(lod, ctx.deadline)
                    if rec ~= nil then
                        rec.rdOff = o; rec.lodCount = num; rec.lod0 = lod; rec.lodIndex = li
                        if #ctx.picks < K.MAX_PICKS then
                            ctx.picks[#ctx.picks + 1] = {
                                rdOff = o, lodCount = num, lodIndex = li, lod0 = lod,
                                numVerts = rec.numVerts, rank = recRank(rec),
                                diag = rec.bbox and rec.bbox.diag or nil,
                                rec = rec,
                            }
                        end
                        best = mergeRec(best, rec)
                    elseif diag == nil and cands ~= nil and #cands > 0 then
                        -- a plausible LOD array whose lod has Stride==12 hits but none validated:
                        -- keep it so beginMesh can dump the candidates + a lod word window for calibration
                        diag = { isDiag = true, rdOff = o, lodCount = num, lod0 = lod, lodIndex = li,
                            cands = cands, gpuNullMaxN = 0 }
                    end
                end
            end
        end
        o = o + 8
    end
    return best or diag
end

-- Walk the USkeletalMesh (anchor addr) for the FSkeletalMeshRenderData pointer that leads to a valid
-- position buffer. Scans the first SMESH_WINDOW bytes as 8-byte slots. Round 14: RETURNS IMMEDIATELY on
-- the first rd that yields a CPU-resident buffer (round-12 behaviour, so a real costume resolves fast and
-- cannot trip the resolve budget), keeping only a GPU-only / diagnostic FALLBACK while scanning. The best
-- LOD *within* the chosen rd is still picked by resolveRenderData. Stamps rdPtr/smeshOff on the winner.
local function resolveMesh(anchor, ctx)
    ctx = ctx or newResolveCtx()
    local fb = nil
    local o = 0
    while o <= K.SMESH_WINDOW do
        if ctxTimedOut(ctx) then break end
        local rd = readPtrAt(anchor + o)
        if ptrOk(rd) then
            local rec = resolveRenderData(rd, ctx)
            if rec ~= nil then
                rec.rdPtr = rd; rec.smeshOff = o
                if isCPU(rec) then
                    rec.resolvePicks = ctx.picks; rec.budgetHit = ctx.budgetHit
                    return rec                              -- real CPU-resident buffer: stop scanning
                end
                fb = mergeRec(fb, rec)                       -- GPU-only / diagnostic: keep as fallback
            end
        end
        o = o + 8
    end
    if fb ~= nil then fb.resolvePicks = ctx.picks; fb.budgetHit = ctx.budgetHit end
    return fb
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

-- One OBJ face token. v/vt/vn indices are all i+1 because UV0 and normals are per-vertex buffers that
-- run 1:1 with positions. Emits "f a", "f a/a", "f a//a" or "f a/a/a" depending on what was decoded.
local function emitFace(job, a, b, c)
    local A, B, C = a + 1, b + 1, c + 1
    if job.hasUV and job.hasNrm then
        return format("f %d/%d/%d %d/%d/%d %d/%d/%d", A, A, A, B, B, B, C, C, C)
    elseif job.hasUV then
        return format("f %d/%d %d/%d %d/%d", A, A, B, B, C, C)
    elseif job.hasNrm then
        return format("f %d//%d %d//%d %d//%d", A, A, B, B, C, C)
    end
    return format("f %d %d %d", A, B, C)
end

-- Finalize: write the .obj (v [+ vt] [+ vn] + optional faces) and the raw .bin files once all stages ran.
local function finalizeJob(job)
    local n = job.rec.numVerts
    local safe = safeName(job.name)
    local idx = job.rec.idx
    local faceInfo = (idx == nil) and "positions only (no index buffer found)"
        or (job.idxBad and "positions only (index buffer found but indices out of range)"
            or format("%d faces from a %d-bit index buffer", #job.faceParts, idx.stride * 8))
    local attrInfo = (job.hasUV and (" +UV0(" .. (job.uvFull and "float" or "half") .. ")") or "")
        .. (job.hasNrm and (" +normals(" .. tostring(job.nrmStride) .. "B tangents)") or "")
    local header = table.concat({
        "# AbsoluteRU TASK-059 render-geometry dump: " .. tostring(job.name),
        "# source: FSkeletalMeshLODRenderData[0] (live memory, render buffers)",
        "# Unreal units (cm), Z up, left-handed; " .. faceInfo .. attrInfo,
        "# vertices=" .. tostring(job.kept) .. "/" .. tostring(n)
            .. (job.bad > 0 and (" (" .. tostring(job.bad) .. " outlier verts flagged)") or "")
            .. (job.short and " (SHORT: buffer ended early)" or ""),
        "o " .. safe,
    }, "\n")
    local parts = { header, table.concat(job.objParts, "\n") }
    if job.hasUV and #job.uvParts > 0 then parts[#parts + 1] = table.concat(job.uvParts, "\n") end
    if job.hasNrm and #job.vnParts > 0 then parts[#parts + 1] = table.concat(job.vnParts, "\n") end
    if idx ~= nil and not job.idxBad and #job.faceParts > 0 then
        parts[#parts + 1] = table.concat(job.faceParts, "\n")
    end
    pcall(writeFile, safe .. ".obj", table.concat(parts, "\n") .. "\n")
    if S.objCache then S.objCache[safe] = true end                        -- cache the write: no re-stat later
    pcall(writeFile, safe .. ".bin", table.concat(job.binParts))           -- raw FVector3f positions
    if idx ~= nil and #job.idxBin > 0 then
        pcall(writeFile, safe .. ".index.bin", table.concat(job.idxBin))   -- raw index buffer
    end
    if job.hasUV and #job.uvBin > 0 then
        pcall(writeFile, safe .. ".uv.bin", table.concat(job.uvBin))       -- raw UV0 elements
    end
    if job.hasNrm and #job.tanBin > 0 then
        pcall(writeFile, safe .. ".tangent.bin", table.concat(job.tanBin)) -- raw tangent elements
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
    local HARD = K.COORD_HARD or 1.0e4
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
            local x = tonumber(fp[i * 3])
            local y = tonumber(fp[i * 3 + 1])
            local z = tonumber(fp[i * 3 + 2])
            local bad
            if x == nil or y == nil or z == nil then
                -- A coord failed to materialise as a number (partial page / edge read). Flag it and
                -- substitute 0 so the chained comparison below can never hit number-vs-nil (BugR7a).
                bad = true
                x = x or 0.0; y = y or 0.0; z = z or 0.0
            else
                bad = x ~= x or y ~= y or z ~= z                       -- NaN
                    or x == math.huge or x == -math.huge or y == math.huge or y == -math.huge
                    or z == math.huge or z == -math.huge
                    or x > HARD or x < -HARD or y > HARD or y < -HARD or z > HARD or z < -HARD
            end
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
    job.stage = "uv"        -- positions accepted; move on to UV0 -> normals -> faces
    return "more"
end

-- UV0 stage: write NumVertices "vt u v" in order (1:1 with positions). Pads unreadable/short tails with
-- "vt 0 0" so vt index i stays aligned with vertex i. Never rejects the mesh (UV is best-effort).
local function streamUV(job, deadline)
    local uv = job.rec.uv
    local n = job.rec.numVerts
    if uv == nil then job.stage = "nrm"; return "more" end
    local uvParts = job.uvParts
    while job.ui < n do
        local remaining = n - job.ui
        local take = math.min(remaining, K.READ_UV)
        local got = readChunk(uv.data + job.ui * uv.stride, take * uv.stride)
        local have = floor(got / uv.stride)
        if have <= 0 then
            -- tail not resident: pad the rest so alignment holds, then stop
            for _ = job.ui, n - 1 do uvParts[#uvParts + 1] = "vt 0 0" end
            job.ui = n
            break
        end
        job.uvBin[#job.uvBin + 1] = S.ffi.string(S.scanBuf, have * uv.stride)
        if uv.full then
            local fp = S.ffi.cast("float*", S.scanBuf)
            for i = 0, have - 1 do
                local u = tonumber(fp[i * 2]) or 0.0
                local v = tonumber(fp[i * 2 + 1]) or 0.0
                if u ~= u then u = 0.0 end
                if v ~= v then v = 0.0 end
                uvParts[#uvParts + 1] = format("vt %.6f %.6f", u, v)
            end
        else
            local hp = S.ffi.cast("uint16_t*", S.scanBuf)
            for i = 0, have - 1 do
                local u = halfToFloat(tonumber(hp[i * 2])) or 0.0
                local v = halfToFloat(tonumber(hp[i * 2 + 1])) or 0.0
                uvParts[#uvParts + 1] = format("vt %.6f %.6f", u, v)
            end
        end
        job.ui = job.ui + have
        if have < take then
            for _ = job.ui, n - 1 do uvParts[#uvParts + 1] = "vt 0 0" end
            job.ui = n
            break
        end
        if nowMs() >= deadline then return "more" end
    end
    job.stage = "nrm"
    return "more"
end

-- Normals stage: decode TangentZ per vertex -> "vn x y z" in order (1:1). Pads short tails with "vn 0 0 1".
local function streamNormals(job, deadline)
    local nrm = job.rec.nrm
    local n = job.rec.numVerts
    if nrm == nil then job.stage = "idx"; return "more" end
    local vnParts = job.vnParts
    local stride = nrm.stride
    while job.ni < n do
        local remaining = n - job.ni
        local take = math.min(remaining, K.READ_NRM)
        local got = readChunk(nrm.data + job.ni * stride, take * stride)
        local have = floor(got / stride)
        if have <= 0 then
            for _ = job.ni, n - 1 do vnParts[#vnParts + 1] = "vn 0 0 1" end
            job.ni = n
            break
        end
        job.tanBin[#job.tanBin + 1] = S.ffi.string(S.scanBuf, have * stride)
        if stride == K.NRM_STRIDE_8 then
            local b = S.ffi.cast("uint8_t*", S.scanBuf)
            for i = 0, have - 1 do
                local o = i * stride + 4                       -- TangentZ second FPackedNormal
                local nx = tonumber(b[o]) / 127.5 - 1.0
                local ny = tonumber(b[o + 1]) / 127.5 - 1.0
                local nz = tonumber(b[o + 2]) / 127.5 - 1.0
                vnParts[#vnParts + 1] = format("vn %.4f %.4f %.4f", nx, ny, nz)
            end
        else
            local s = S.ffi.cast("int16_t*", S.scanBuf)
            for i = 0, have - 1 do
                local o = i * (stride / 2) + 4                 -- int16 index: TangentZ at byte +8
                local nx = tonumber(s[o]) / 32767.0
                local ny = tonumber(s[o + 1]) / 32767.0
                local nz = tonumber(s[o + 2]) / 32767.0
                vnParts[#vnParts + 1] = format("vn %.4f %.4f %.4f", nx, ny, nz)
            end
        end
        job.ni = job.ni + have
        if have < take then
            for _ = job.ni, n - 1 do vnParts[#vnParts + 1] = "vn 0 0 1" end
            job.ni = n
            break
        end
        if nowMs() >= deadline then return "more" end
    end
    job.stage = "idx"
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
                if a == nil or b == nil or c == nil or a >= n or b >= n or c >= n then
                    job.idxBad = true; break
                end
                faceParts[#faceParts + 1] = emitFace(job, a, b, c)
            end
        else
            local p = S.ffi.cast("uint32_t*", S.scanBuf)
            for t = 0, have - 1, 3 do
                local a, b, c = tonumber(p[t]), tonumber(p[t + 1]), tonumber(p[t + 2])
                if a == nil or b == nil or c == nil or a >= n or b >= n or c >= n then
                    job.idxBad = true; break
                end
                faceParts[#faceParts + 1] = emitFace(job, a, b, c)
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

-- Stage pipeline: pos -> uv -> nrm -> idx (-> finalize). Each stage advances job.stage and returns
-- "more"; we keep running stages while budget remains so a small mesh finishes in one tick. streamPositions
-- may return "reject" (quality gate); only it rejects. streamIndices finalizes and returns "ok".
local function streamStep(job)
    local deadline = nowMs() + S.scanBudgetMs
    S.pgOk = false                         -- drop the page-safety cache so this tick re-verifies live
    while true do
        local st = job.stage
        if st == "pos" then
            local r = streamPositions(job, deadline)
            if r == "reject" then return r end
            if job.stage == "pos" then return "more" end        -- budget hit mid-positions
        elseif st == "uv" then
            streamUV(job, deadline)
            if job.stage == "uv" then return "more" end
        elseif st == "nrm" then
            streamNormals(job, deadline)
            if job.stage == "nrm" then return "more" end
        else
            return streamIndices(job, deadline)                 -- "idx": finalizes -> "ok"
        end
        if nowMs() >= deadline then return "more" end
    end
end

-- Treat compReal as a real USkeletalMeshComponent and find its SkeletalMesh: scan the first
-- COMP_WINDOW bytes for a heap pointer that resolves as a skeletal mesh (self-validating; the
-- USkinnedMeshComponent SkeletalMesh/SkinnedAsset UObject* offset is unknown but this finds it).
-- Prefers a CPU-valid buffer; falls back to a diagnostic/GPU-only hit (still the right mesh object).
local function scanComponentForMesh(compReal, ctx)
    ctx = ctx or newResolveCtx()
    local o, tries = 0, 0
    local fb = nil
    while o <= K.COMP_WINDOW and tries < K.COMP_TRIES do
        if ctxTimedOut(ctx) then break end
        local p = readPtrAt(compReal + o)
        if ptrOk(p) and inHeap(p) then
            tries = tries + 1
            local rec = resolveMesh(p, ctx)
            if rec ~= nil then
                rec.meshFrom = format("comp+0x%X->0x%X", o, p)
                if isCPU(rec) then return rec end           -- round 14: first real mesh pointer wins, stop
                if fb == nil then fb = rec end              -- GPU-only / diagnostic: keep as fallback
            end
        end
        o = o + 8
    end
    return fb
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
    -- Round 14: RETURN on the first anchor that yields a CPU-resident buffer (round-12 behaviour, which
    -- actually resolved real costumes), keeping only a GPU-only / diagnostic FALLBACK. ctx.deadline is a
    -- single generous SAFETY ceiling across the whole sweep so a no-heap object (SK_Sun_0) cannot freeze;
    -- a real mesh returns long before it. The round-13 LOD-selection win (best LOD0 by max vertices +
    -- stability defer) still applies to whatever record we return, via finalize() below and beginMesh.
    local ctx = newResolveCtx()
    local function finalize(rec, resolvedVia)
        rec.resolvePicks = ctx.picks
        rec.budgetHit = ctx.budgetHit
        if isCPU(rec) then
            -- a bigger LOD exists but only its GPU-resident (null-Data) copy was seen => writing this
            -- smaller CPU LOD would be wrong; mark it so beginMesh defers to a later pass instead.
            rec.deferGpuLod = (rec.gpuNullMaxN or 0) > (rec.numVerts or 0)
            diag[#diag + 1] = "  -> RESOLVED " .. tostring(resolvedVia or rec.anchorHow)
                .. format("  NumVerts=%d lod#=%s", rec.numVerts or 0, tostring(rec.lodIndex))
                .. (rec.deferGpuLod and format(" (DEFER: a %d-vert GPU-only LOD exists)", rec.gpuNullMaxN) or "")
                .. (rec.budgetHit and " [resolve budget hit]" or "")
        else
            diag[#diag + 1] = "  -> only a "
                .. (rec.isDiag and "diagnostic (no CPU-valid buffer)" or "GPU-only") .. " record via "
                .. tostring(rec.anchorHow) .. (rec.budgetHit and " [resolve budget hit]" or "")
        end
        return rec
    end
    local fb = nil
    -- 1) direct: an anchor that IS the USkeletalMesh (box-deref lands on the real mesh object)
    for _, a in ipairs(anchors) do
        if ctxTimedOut(ctx) then break end
        local rec = resolveMesh(a.addr, ctx)
        if rec ~= nil then
            rec.anchorHow = a.how; rec.anchorAddr = a.addr
            if isCPU(rec) then return finalize(rec, "direct via " .. a.how) end
            if fb == nil then fb = rec end
        end
    end
    -- 2) indirect: an anchor that is a real COMPONENT -> scan it for the mesh pointer
    for _, a in ipairs(anchors) do
        if ctxTimedOut(ctx) then break end
        if inHeap(a.addr) then
            local rec = scanComponentForMesh(a.addr, ctx)
            if rec ~= nil then
                rec.anchorHow = a.how .. "/" .. tostring(rec.meshFrom)
                if isCPU(rec) then
                    return finalize(rec, "via component scan " .. a.how .. " " .. tostring(rec.meshFrom))
                end
                if fb == nil then fb = rec end
            end
        end
    end
    if fb ~= nil then return finalize(fb) end
    diag[#diag + 1] = "  -> NOT resolved from any anchor"
        .. (ctx.budgetHit and " [resolve budget hit]" or "")
    return nil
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

-- Round 13 diagnostic: for the first MAX_LODPICK meshes, write mesh_lodpick_<name>.txt listing EVERY LOD
-- the resolver examined (rd offset, LOD array index, NumVertices, bbox diagonal, CPU/GPU/diag rank) and
-- which one was chosen and why. `reason` names the outcome (chosen / deferred-gpu / deferred-unstable).
-- This is the ground truth for Bug A/B/C: wrong-LOD picks and partial reads are visible row by row.
local function writeLodPick(name, rec, reason, extra)
    S.lodPicked = S.lodPicked or {}
    if not S.lodPicked[name] then
        if (S.lodPickCount or 0) >= K.MAX_LODPICK then return end   -- cap DISTINCT meshes, not re-passes
        S.lodPickCount = (S.lodPickCount or 0) + 1
        S.lodPicked[name] = true
    end
    local lines = {
        "[AbsruMeshDump] LOD pick (round 13)  mesh=" .. tostring(name) .. "  at=" .. stampNow(),
        "columns: rdOff  lod#  NumVertices  bboxDiag(cm)  rank(2=CPU,1=GPU-only,0=diag)  <- CHOSEN",
        "outcome: " .. tostring(reason) .. (extra and ("  " .. extra) or ""),
        "",
    }
    local picks = rec and rec.resolvePicks or nil
    if picks == nil or #picks == 0 then
        lines[#lines + 1] = "  (no LOD candidates recorded)"
    else
        for _, p in ipairs(picks) do
            local chosen = (rec ~= nil and p.rec == rec)
            lines[#lines + 1] = format("  +0x%-4X lod#%-2d NumVerts=%-8s diag=%-9s rank=%d%s",
                p.rdOff or 0, p.lodIndex or -1, tostring(p.numVerts),
                p.diag and format("%.1f", p.diag) or "n/a", p.rank or -1,
                chosen and "   <- CHOSEN" or "")
        end
    end
    if rec ~= nil then
        lines[#lines + 1] = ""
        lines[#lines + 1] = format("chosen: lod#%s NumVerts=%s lod0=0x%X  gpuNullMaxN=%s  budgetHit=%s",
            tostring(rec.lodIndex), tostring(rec.numVerts), rec.lod0 or 0,
            tostring(rec.gpuNullMaxN), tostring(rec.budgetHit))
    end
    pcall(writeFile, "mesh_lodpick_" .. safeName(name) .. ".txt", table.concat(lines, "\n") .. "\n")
end

-- Resolve one mesh's geometry and, if positions are readable, start streaming it. Returns "stream"
-- (job started, S.job set) or "done" (nothing to stream -> move on). Every outcome is probed once.
local function beginMesh(entry)
    S.pgOk = false                         -- fresh page-safety cache for this mesh's scans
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
    -- Round 13: the record is CPU-valid, but before committing geometry vet the pick. (a) deferGpuLod: a
    -- LARGER LOD exists whose only readable copy right now is GPU-resident (null Data) -> the CPU buffer we
    -- have is a smaller/far LOD; DEFER (retry a later pass, the big one may stream a CPU copy in) rather than
    -- write the wrong mesh (the visionary_Coat_004 456-vs-15830 symptom). (b) stability: read the spread
    -- bbox twice; if it diverges the buffer is still streaming -> DEFER, do NOT write a partial/garbage mesh
    -- (the Azk_Hair tiny-bbox / Merrisa_Hair 106->162cm symptoms). mesh_lodpick records what was seen.
    if rec.deferGpuLod then
        writeLodPick(entry.name, rec, "DEFERRED: a bigger GPU-only LOD exists",
            format("chosenN=%d gpuNullMaxN=%d", rec.numVerts, rec.gpuNullMaxN or 0))
        failRetry(entry.name)
        return "done"
    end
    local stable, d1, d2 = stableRead(rec.posData, rec.numVerts)
    if not stable then
        writeLodPick(entry.name, rec, "DEFERRED: unstable read (still streaming)",
            format("spreadDiag d1=%s d2=%s", tostring(d1), tostring(d2)))
        failRetry(entry.name)
        return "done"
    end
    writeLodPick(entry.name, rec, "chosen (stable CPU LOD)",
        format("NumVerts=%d spreadDiag=%s cm", rec.numVerts, tostring(d1)))
    -- Round 6/7: also locate the triangle index buffer (faces -> solid body) plus UV0 (texture/colour)
    -- and the tangent buffer (normals). All self-validating; UV/normals are optional and never regress
    -- positions+faces. Calibration dump still written for anything not decoded (skin weights).
    -- Round 12: collect the index-count reconciliation for the first MAX_NUMWHY meshes (Bug 1 diagnostic),
    -- and log the name<->geometry binding (Bug 2). findIndexBuffer itself is now HARD-capped at
    -- IDX_BUDGET_MS (Bug 3), so a mesh whose buffer is hard to find can no longer block the thread.
    local idxDiag = ((S.numWhy or 0) < K.MAX_NUMWHY) and { cands = {} } or nil
    local idx = findIndexBuffer(rec.lod0, rec.numVerts, idxDiag)
    rec.idx = idx
    dumpBind(entry, rec)
    if idxDiag ~= nil then dumpNumWhy(entry.name, rec.lod0, rec.numVerts, idxDiag, idx) end
    local uv = findUVBuffer(rec.lod0, rec.numVerts, rec.posData)
    rec.uv = uv
    local nrm = findTangentBuffer(rec.lod0, rec.numVerts, rec.posData, uv and uv.data or nil)
    rec.nrm = nrm
    dumpGeomCalib(entry.name, rec.lod0, rec.numVerts, idx, uv, nrm)
    dumpIdxProbe(entry.name, rec.lod0, rec.numVerts)   -- round 11: always localise the index buffer (B)
    local idxNote = idx ~= nil
        and format("; index Data=0x%X Num=%d(from=%s rawNum=%s runLen=%d) stride=%d tris=%d -> faces+index.bin",
            idx.data, idx.num, tostring(idx.from), tostring(idx.rawNum), idx.runLen or 0,
            idx.stride, floor(idx.num / 3))
        or "; index NOT found (positions only; see mesh_numwhy_/mesh_idx_" .. safeName(entry.name) .. ".txt)"
    local uvNote = uv ~= nil and format("; UV0 Data=0x%X stride=%d(%s)", uv.data, uv.stride,
        uv.full and "float" or "half") or "; UV0 NOT found"
    local nrmNote = nrm ~= nil and format("; tangents Data=0x%X stride=%d", nrm.data, nrm.stride)
        or "; tangents NOT found"
    probeOnce(entry.name, head .. detail .. "\n  bbox " .. bbLine(rec.bbox)
        .. format(" distinct=%d", rec.bbox.distinct or 0)
        .. "\n  Stride==12 candidates:\n" .. candLines(rec.cands)
        .. "\n  first verts: " .. (function()
            local p = {}
            for _, v in ipairs(rec.bbox.first) do p[#p + 1] = format("(%.1f,%.1f,%.1f)", v.x, v.y, v.z) end
            return table.concat(p, " ")
        end)()
        .. "\n  -> CPU copy present; streaming " .. tostring(rec.numVerts) .. " positions to "
        .. safeName(entry.name) .. ".obj/.bin" .. idxNote .. uvNote .. nrmNote)
    S.job = {
        name = entry.name, rec = rec, vi = 0, objParts = {}, binParts = {}, short = false,
        bad = 0, kept = 0, xset = {}, xdistinct = 0, diverse = false,
        stage = "pos", ii = 0, faceParts = {}, idxBin = {}, idxBad = false,
        hasUV = uv ~= nil, uvFull = uv and uv.full or false, ui = 0, uvParts = {}, uvBin = {},
        hasNrm = nrm ~= nil, nrmStride = nrm and nrm.stride or 0, ni = 0, vnParts = {}, tanBin = {},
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
-- PERF (round 11): the on-disk check hit the engine's BlueprintPathsLibrary.FileExists for EVERY shown
-- mesh on EVERY pass -- a synchronous engine/disk stat storm that piled up each tick. Now each unique name
-- is stat'd AT MOST ONCE (result cached in S.objCache); every later pass is a pure in-memory lookup, so an
-- idle re-walk does ZERO disk stats. finalizeJob marks a freshly written .obj in the cache too.
local function isNew(name)
    if S.seen[name] then return false end
    local key = safeName(name)
    local cached = S.objCache and S.objCache[key]
    if cached == nil then
        cached = fileExists(S.dir .. key .. ".obj") == true
        if S.objCache then S.objCache[key] = cached end
    end
    if cached then
        S.seen[name] = true
        return false
    end
    return true
end

-- Build the work queue of unseen meshes for this pass. Profiled (round 11): gatherMeshes (the engine world
-- walk) and the isNew filter (now in-memory, see isNew) are timed into S.perf so mesh_perf.txt can show
-- whether EITHER is the thread-stall culprit.
local function startPass()
    local tPass0 = os.clock()
    S.pass = S.pass + 1
    local ctx = worldCtx()
    local tGather0 = os.clock()
    local found = gatherMeshes(ctx)
    local gatherMs = (os.clock() - tGather0) * 1000
    local p = S.perf or {}
    p.gatherCalls = (p.gatherCalls or 0) + 1
    p.gatherMsLast, p.gatherLastCount = gatherMs, #found
    if gatherMs > (p.gatherMsMax or -1) then p.gatherMsMax, p.gatherMsMaxCount = gatherMs, #found end
    local queue = {}
    for _, entry in ipairs(found) do
        if isNew(entry.name) then
            queue[#queue + 1] = entry
        end
    end
    S.queue = queue
    S.qi = 1
    S.job = nil
    local passMs = (os.clock() - tPass0) * 1000
    p.passCalls = (p.passCalls or 0) + 1
    p.passMsLast = passMs
    if passMs > (p.passMsMax or -1) then p.passMsMax = passMs end
    S.perf = p
    return #queue, #found
end

-- Round-11 profiling: dump the per-phase wall timings so the 10-min entry stall can be pinned to a phase
-- (setup / enumScanRegions / gatherMeshes / startPass / streamStep / beginMesh) regardless of whether the
-- culprit is MeshDump at all. Written at setup and at every pass boundary -- infrequent, never in a hot loop.
local function writePerf(note)
    local p = S.perf or {}
    local function ms(v) return v == nil and "n/a" or format("%.1f ms", v) end
    pcall(writeFile, "mesh_perf.txt", table.concat({
        "[AbsruMeshDump] perf  at=" .. stampNow() .. (note and ("  (" .. note .. ")") or ""),
        "pass=" .. tostring(S.pass) .. "  captured=" .. tostring(S.captured),
        "ensureSetup total : " .. ms(p.setupMs),
        "  enumScanRegions : " .. ms(p.enumMs) .. "  regions=" .. tostring(p.enumRegions),
        "gatherMeshes      : last=" .. ms(p.gatherMsLast) .. " (" .. tostring(p.gatherLastCount) .. " meshes)"
            .. "  max=" .. ms(p.gatherMsMax) .. " (" .. tostring(p.gatherMsMaxCount) .. ")  calls=" .. tostring(p.gatherCalls),
        "startPass         : last=" .. ms(p.passMsLast) .. "  max=" .. ms(p.passMsMax) .. "  calls=" .. tostring(p.passCalls),
        "streamStep (1x)   : max=" .. ms(p.stepMsMax) .. "  mesh=" .. tostring(p.stepMsMaxName),
        "beginMesh  (1x)   : max=" .. ms(p.beginMsMax) .. "  mesh=" .. tostring(p.beginMsMaxName),
        "note: STEP_SEC=" .. tostring(K.STEP_SEC) .. "  RESCAN_SEC=" .. tostring(K.RESCAN_SEC)
            .. "  objCache=" .. tostring(S.objCache and "on" or "off"),
    }, "\n") .. "\n")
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
        writePerf("setup done")
        S.phase = "scan"
    end
    if S.phase == "scan" then
        local newCount = startPass()
        writeProgress("pass " .. tostring(S.pass) .. ": " .. tostring(newCount) .. " new mesh(es)")
        writePerf("pass " .. tostring(S.pass) .. " scanned")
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
            local tStep0 = os.clock()
            local status = streamStep(S.job)
            local stepMs = (os.clock() - tStep0) * 1000
            if stepMs > (S.perf.stepMsMax or -1) then
                S.perf.stepMsMax, S.perf.stepMsMaxName = stepMs, S.job and S.job.name
            end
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
        local tBegin0 = os.clock()
        local r = beginMesh(entry)       -- sets S.job on "stream"
        local beginMs = (os.clock() - tBegin0) * 1000
        if beginMs > (S.perf.beginMsMax or -1) then
            S.perf.beginMsMax, S.perf.beginMsMaxName = beginMs, entry.name
        end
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
    local tSetup0 = os.clock()
    S.perf = S.perf or {}
    S.objCache = S.objCache or {}           -- perf: on-disk .obj existence cache (stat each name once ever)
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
    -- Live page-safety (pageSafe): reuse one MBI + the kernel32 VirtualQuery binding for every read.
    S.k32 = k32
    S.mbi = ffi.new("AbsruMDMBI")
    S.mbiSize = ffi.sizeof(S.mbi)
    S.band = require("bit").band
    S.pgOk = false
    S.bufCap = 16 * K.PAGE
    S.buf = ffi.new("uint8_t[?]", S.bufCap)
    S.readN = ffi.new("size_t[1]")
    S.scanCap = K.READ_VERTS * K.POS_STRIDE      -- >= one streaming read
    S.scanBuf = ffi.new("uint8_t[?]", S.scanCap)
    S.scanBudgetMs = math.min(tonumber(S.budgetMs) or 8, K.SCAN_BUDGET_MS)

    local tEnum0 = os.clock()
    local okReg, image, private, mapped = pcall(enumScanRegions, ffi, k32)
    S.perf.enumMs = (os.clock() - tEnum0) * 1000
    if not okReg or type(image) ~= "table" then
        return false, "regions: " .. tostring(image)
    end
    S.perf.enumRegions = #image + #private + #(mapped or {})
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
    S.perf.setupMs = (os.clock() - tSetup0) * 1000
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
    local function wu16(b, o, v) ffi.cast("uint16_t*", ffi.cast("uint8_t*", b) + o)[0] = v end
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
    local lod0 = alloc(K.LOD_WINDOW + 0x40)   -- full scan-window size: the 0x980 buffer sweep stays inside
                                              -- this zero-filled lod, never reading a neighbouring alloc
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

    -- Round-11 DEREF index buffer (allocated LAST so it cannot shift the addresses the resolve/comp tests
    -- above depend on): lod0+0x80 -> container (FRawStaticIndexBuffer16or32) whose inline TArray{Data,Num}
    -- holds the indices. This is the costume layout -- the index buffer is reached through ONE deref, NOT a
    -- direct lod0 slot. findIndexBuffer's pass-2 must locate it. uint16 (N=100 <= 65536 => UE uses 16-bit),
    -- so stride 2. Non-trivial first triangle (NOT 0,1,2,3) to prove monotonicity is not required.
    local idxBuf = alloc(300 * 4)       -- footprint kept 1200B so uvBuf/tanBuf below keep their addresses;
    for i = 0, 299 do wu16(idxBuf, i * 2, (i * 17 + 5) % N) end   -- TArray data is the first 600B (uint16)
    -- idxObj is placed at a lod0 slot (0x80), so findTangentBuffer will read it and run validateTangent
    -- over 100 verts x stride 16 = 1600B. Give it >=1600B of zero-filled headroom past the 16B header so
    -- those out-of-bounds tangent reads land on zeros (len 0 -> fails the unit band) DETERMINISTICALLY,
    -- instead of on allocator garbage that occasionally validates as stride-16 tangents. Real meshes never
    -- hit this: their containers sit among page-sized buffers. The TArray fields below are unchanged.
    local idxObj = alloc(0x800)
    wptr(idxObj, 0x00, A(idxBuf))       -- TArray.Data
    wu32(idxObj, 0x08, 300)             -- TArray.Num
    wu32(idxObj, 0x0C, 300)             -- TArray.Max
    wptr(lod0, 0x80, A(idxObj))         -- FMultiSizeIndexContainer.IndexBuffer ptr (the deref container)
    -- Round-7 UV0 (full float, 1 channel, stride 8) and tangents (2x FPackedNormal, stride 8). The UV
    -- detector must pick these out of lod0 (excluding posBuf), and the tangent detector must accept them
    -- by decoded unit length. Values: UV in [0,1]; TangentZ ~= (0,0,1).
    local uvBuf = alloc(N * 8)
    for i = 0, N - 1 do wf32(uvBuf, i * 8, (i % 10) / 10.0); wf32(uvBuf, i * 8 + 4, (i % 7) / 7.0) end
    wptr(lod0, 0x90, A(uvBuf))
    local tanBuf = alloc(N * 8)
    local tb = ffi.cast("uint8_t*", tanBuf)
    for i = 0, N - 1 do
        tb[i * 8 + 0] = 255; tb[i * 8 + 1] = 127; tb[i * 8 + 2] = 127; tb[i * 8 + 3] = 127   -- TangentX
        tb[i * 8 + 4] = 127; tb[i * 8 + 5] = 127; tb[i * 8 + 6] = 255; tb[i * 8 + 7] = 127   -- TangentZ ~(0,0,1)
    end
    wptr(lod0, 0xA0, A(tanBuf))
    rebuildRegions()                    -- include idxBuf/idxObj/uvBuf/tanBuf in inHeap()
    local idxFound = findIndexBuffer(A(lod0), N)
    local uvFound = findUVBuffer(A(lod0), N, A(posBuf))
    local nrmFound = findTangentBuffer(A(lod0), N, A(posBuf), uvFound and uvFound.data or nil)
    -- Round-8 page-safety: a committed buffer is safe; an unmapped address is not (would AV if deref'd).
    local pgGood = pageSafe(A(posBuf), 48)
    local pgBad = pageSafe(0xDEADBEE000, 16)
    -- Round-10 structural inline-TArray detection. A minimal lod0 whose ONLY index buffer is a CPU copy at
    -- a DIRECT slot (SouthCat's real +0x4A0) with { Data, Num@+8, Max@+0xC }. There is NO deref container,
    -- so the old fallback could not find it; findIndexBuffer must anchor on the TArray structure.
    local sigLod = alloc(K.LOD_WINDOW + 0x40)
    local sigIdx = alloc(300 * 2)
    for i = 0, 299 do wu16(sigIdx, i * 2, i % N) end       -- monotonic 0..N-1 (ascending) -> stride 2
    wptr(sigLod, 0x4A0, A(sigIdx))      -- Data at a direct lod0 slot (no container to deref)
    wu32(sigLod, 0x4A8, 300)            -- inline TArray.Num at Data_slot + 8
    wu32(sigLod, 0x4AC, 300)            -- inline TArray.Max
    rebuildRegions()
    local sigFound = findIndexBuffer(A(sigLod), N)
    -- Round-10 key case: a NON-monotonic but valid index buffer (first triangle's verts are not 0,1,2,3),
    -- plus a GARBAGE block (indices >= numVerts) at an EARLIER slot. The structural anchor must SKIP the
    -- garbage and pick the real buffer -- proving round 9's monotonicity requirement is gone and garbage is
    -- still rejected by the in-range sample check.
    local shufLod = alloc(K.LOD_WINDOW + 0x40)
    local garIdx = alloc(300 * 2)
    for i = 0, 299 do wu16(garIdx, i * 2, N + 50 + (i % 7)) end   -- all >= numVerts => must be rejected
    wptr(shufLod, 0x100, A(garIdx)); wu32(shufLod, 0x108, 300); wu32(shufLod, 0x10C, 300)
    local shufIdx = alloc(300 * 2)
    for i = 0, 299 do wu16(shufIdx, i * 2, (i * 37 + 13) % N) end -- in-range, NON-monotonic, >=8 distinct
    wptr(shufLod, 0x200, A(shufIdx)); wu32(shufLod, 0x208, 300); wu32(shufLod, 0x20C, 300)
    rebuildRegions()
    local shufFound = findIndexBuffer(A(shufLod), N)
    local shufIsReal = shufFound ~= nil and shufFound.data == A(shufIdx)
    -- Round-10: a lod0 whose only candidate is a garbage block must yield NO index buffer (not a false hit).
    -- NOTE: full LOD_WINDOW size so the 0x980 scan stays inside this zero-filled lod and never reads a
    -- NEIGHBOURING test buffer (round 12's run-based screen would otherwise pick up an adjacent real buffer;
    -- in-game lod0 is a real full-size struct so the scan never leaves it).
    local garLod = alloc(K.LOD_WINDOW + 0x40)
    local garOnly = alloc(300 * 2)
    for i = 0, 299 do wu16(garOnly, i * 2, N + 100) end
    wptr(garLod, 0x10, A(garOnly)); wu32(garLod, 0x18, 300); wu32(garLod, 0x1C, 300)
    rebuildRegions()
    local garFound = findIndexBuffer(A(garLod), N)
    -- Round-11 stride rule: a uint32 index buffer on a BIG mesh (NumVertices > 65536) must detect as
    -- stride 4, not be mis-read as stride 2. Num must be >= NumVertices, so use bigN indices.
    local bigLod = alloc(K.LOD_WINDOW + 0x40)
    local bigN = 70000
    local bigNum = 70002                               -- divisible by 3, >= bigN
    local bigIdx = alloc(bigNum * 4)
    for i = 0, bigNum - 1 do wu32(bigIdx, i * 4, (i * 131 + 7) % bigN) end
    wptr(bigLod, 0x120, A(bigIdx)); wu32(bigLod, 0x128, bigNum); wu32(bigLod, 0x12C, bigNum)
    rebuildRegions()
    local bigFound = findIndexBuffer(A(bigLod), bigN)
    -- Round-12 BYTE-COUNT case (the 86/89 costume layout): a deref container whose TArray.Num is a BYTE
    -- count, not an index count. FRawStaticIndexBuffer16or32 holds TArray<uint8>, so Num = indices*stride.
    -- 300 uint16 indices => Num must read 600 bytes. Round 11 (Num%3==0 as a gate + Num-as-count) would set
    -- num=600 (200 bogus "triangles") or reject; round 12 must reconcile Num/stride=300 via the measured
    -- boundary. A sentinel >= N right after the 300 indices pins the run end so as-count=600 cannot overshoot.
    local byteLod = alloc(K.LOD_WINDOW + 0x40)
    local byteIdx = alloc(300 * 2 + 16)
    for i = 0, 299 do wu16(byteIdx, i * 2, (i * 29 + 11) % N) end   -- in-range, non-monotonic, >=8 distinct
    wu16(byteIdx, 300 * 2, N + 7)                                   -- boundary sentinel: run stops at 300
    local byteObj = alloc(K.IDX_OBJ_WINDOW + 0x20)   -- cover the deref scan window with zero-fill (no neighbour)
    wptr(byteObj, 0x00, A(byteIdx)); wu32(byteObj, 0x08, 600); wu32(byteObj, 0x0C, 600)  -- Num/Max in BYTES
    wptr(byteLod, 0x80, A(byteObj))
    rebuildRegions()
    local byteFound = findIndexBuffer(A(byteLod), N)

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
        uvFound = uvFound ~= nil,
        uvStride = uvFound and uvFound.stride,
        uvFull = uvFound and uvFound.full,
        nrmFound = nrmFound ~= nil,
        nrmStride = nrmFound and nrmFound.stride,
        pgGood = pgGood,
        pgBad = pgBad,
        sigFound = sigFound ~= nil,
        sigNum = sigFound and sigFound.num,
        sigStride = sigFound and sigFound.stride,
        shufFound = shufFound ~= nil,
        shufNum = shufFound and shufFound.num,
        shufStride = shufFound and shufFound.stride,
        shufIsReal = shufIsReal,
        garRejected = garFound == nil,
        bigFound = bigFound ~= nil,
        bigStride = bigFound and bigFound.stride,
        bigNumOut = bigFound and bigFound.num,
        byteFound = byteFound ~= nil,
        byteNum = byteFound and byteFound.num,
        byteStride = byteFound and byteFound.stride,
        byteFrom = byteFound and byteFound.from,
        byteData = byteFound and (byteFound.data == A(byteIdx)),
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
    local function newJob(name, buf, n, idx, uv, nrm)
        return { name = name, rec = { numVerts = n, posData = A(buf), idx = idx, uv = uv, nrm = nrm },
            vi = 0, objParts = {}, binParts = {}, short = false, bad = 0, kept = 0,
            xset = {}, xdistinct = 0, diverse = false,
            stage = "pos", ii = 0, faceParts = {}, idxBin = {}, idxBad = false,
            hasUV = uv ~= nil, uvFull = uv and uv.full or false, ui = 0, uvParts = {}, uvBin = {},
            hasNrm = nrm ~= nil, nrmStride = nrm and nrm.stride or 0, ni = 0, vnParts = {}, tanBin = {} }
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

    -- Round-7 textured: positions + index + UV0 (full) + tangents. Expect N vt, N vn, and faces in the
    -- "f a/a/a" form (v/vt/vn indices all equal, 1:1 per vertex).
    local tb2 = alloc(N * 12)
    for i = 0, N - 1 do wf32(tb2, i * 12, i * 0.5); wf32(tb2, i * 12 + 4, i * 0.3); wf32(tb2, i * 12 + 8, i * 0.2) end
    local tUV = alloc(N * 8)
    for i = 0, N - 1 do wf32(tUV, i * 8, (i % 10) / 10.0); wf32(tUV, i * 8 + 4, (i % 7) / 7.0) end
    local tTan = alloc(N * 8)
    local tp = ffi.cast("uint8_t*", tTan)
    for i = 0, N - 1 do
        tp[i * 8 + 4] = 127; tp[i * 8 + 5] = 127; tp[i * 8 + 6] = 255; tp[i * 8 + 7] = 127   -- TangentZ ~(0,0,1)
    end
    local tIdx = alloc(300 * 4)
    for i = 0, 299 do wu32(tIdx, i * 4, i % N) end
    local jt = newJob("textured", tb2, N, { data = A(tIdx), num = 300, stride = 4 },
        { data = A(tUV), stride = 8, full = true }, { data = A(tTan), stride = 8 })
    local stx = run(jt)
    local face0 = jt.faceParts[1]

    return {
        goodStatus = sg, goodKept = jg.kept, goodBad = jg.bad,
        uniStatus = su, uniDistinct = ju.xdistinct,
        garStatus = sr, garBad = jr.bad,
        meshStatus = sm, meshFaces = #jm.faceParts, meshIdxBad = jm.idxBad,
        texStatus = stx, texFaces = #jt.faceParts, texVT = #jt.uvParts, texVN = #jt.vnParts,
        texFace0 = face0,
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
