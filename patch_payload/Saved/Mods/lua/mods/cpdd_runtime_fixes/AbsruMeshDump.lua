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
    SMESH_WINDOW = 0x1400,    -- bytes of USkeletalMesh scanned for the FSkeletalMeshRenderData pointer
    RD_WINDOW = 0x48,         -- bytes of FSkeletalMeshRenderData scanned for the LODRenderData TArray
    LOD_WINDOW = 0x980,       -- bytes of FSkeletalMeshLODRenderData scanned for the position-buffer sig
    MAX_LODS = 12,            -- plausible LODRenderData.Num
    POS_STRIDE = 12,          -- FPositionVertexBuffer.Stride for FVector3f positions
    MIN_VERTS = 8,
    MAX_VERTS = 4000000,
    COORD_MAX = 1.0e6,        -- |coord| sanity (Unreal units, cm)
    BBOX_MIN = 0.05,          -- min bounding-box diagonal (cm) to reject a degenerate/zero buffer
    BBOX_MAX = 5.0e5,
    VERT_SAMPLE = 48,         -- vertices read to validate a candidate buffer
    READ_VERTS = 4096,        -- vertices per RPM while streaming the whole buffer
    MAX_MESHES = 256,         -- cap on distinct meshes tracked in one session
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

-- This build's __tostring prints "<Type>: <16 hex>" with no 0x prefix (e.g. "USkeletalMesh: 00000000275D13D8").
local function parseHex(text)
    if type(text) ~= "string" then return nil end
    local hex = text:match(":%s(%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)")
    if hex ~= nil then
        local v = castHex(hex)
        if v ~= nil then return v end
    end
    local hx = text:match("0[xX](%x+)")
    if hx ~= nil and #hx >= 8 and #hx <= 16 then return castHex(hx) end
    return nil
end

-- Returns the raw C++ address (Lua number) of an slua UObject, or nil, plus how it was found.
local function rawAddr(obj)
    local okTs, text = pcall(tostring, obj)
    text = (okTs and type(text) == "string") and text or nil
    local addr = parseHex(text)
    if addr ~= nil then return addr, "tostring", text end
    for _, name in ipairs(ADDR_METHODS) do
        local method = get(obj, name)
        if type(method) == "function" then
            local okc, res = pcall(method, obj)
            if okc and res ~= nil then
                if type(res) == "number" then
                    local okv, v = pcall(function() return tonumber(S.ffi.cast("uintptr_t", res)) end)
                    if okv and v ~= nil and v ~= 0 then return v, name, text end
                else
                    local p = parseHex(tostring(res))
                    if p ~= nil then return p, name, text end
                end
            end
        end
    end
    return nil, "none", text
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
        read = read, diag = diag, first = first,
        min = { minx, miny, minz }, max = { maxx, maxy, maxz },
    }
end

-- Scan a FSkeletalMeshLODRenderData (at lod0) for the FPositionVertexBuffer signature:
--   ... VertexData(ptr) Data(ptr) Stride(u32==12) NumVertices(u32) ...
-- Returns a record { posData, numVerts, vertexDataPtr, dataNull, bbox } or nil. dataNull=true means
-- the Stride==12 header was found but Data is 0 (CPU copy stripped -> GPU-only).
local function findPositionBuffer(lod0)
    local best = nil
    local headerOnly = nil
    local o = 16  -- skip RenderSections TArray; Data pointers sit before the stride word
    while o <= K.LOD_WINDOW do
        local stride = readU32At(lod0 + o)
        if stride == K.POS_STRIDE then
            local n = readU32At(lod0 + o + 4)
            if n ~= nil and n >= K.MIN_VERTS and n <= K.MAX_VERTS then
                local dataPtr = readPtrAt(lod0 + o - 8)
                local vertexDataPtr = readPtrAt(lod0 + o - 16)
                if ptrOk(dataPtr) then
                    local bbox = sampleVerts(dataPtr, n)
                    if bbox ~= nil and bbox.diag >= K.BBOX_MIN and bbox.diag <= K.BBOX_MAX then
                        if best == nil or n > best.numVerts then
                            best = {
                                posData = dataPtr, numVerts = n, vertexDataPtr = vertexDataPtr,
                                dataNull = false, bbox = bbox, sigOff = o,
                            }
                        end
                    end
                elseif (dataPtr == 0 or dataPtr == nil) and headerOnly == nil then
                    headerOnly = {
                        posData = 0, numVerts = n, vertexDataPtr = vertexDataPtr,
                        dataNull = true, bbox = nil, sigOff = o,
                    }
                end
            end
        end
        o = o + 4
    end
    return best or headerOnly
end

-- Given a candidate FSkeletalMeshRenderData pointer, read LODRenderData (TArray) at some offset in
-- its first RD_WINDOW bytes, follow element[0], and look for the position buffer. Returns a resolved
-- record augmented with rdOff/lodCount/lod0, or nil.
local function resolveRenderData(rd)
    local o = 0
    while o <= K.RD_WINDOW do
        local dataArr = readPtrAt(rd + o)
        local num = readU32At(rd + o + 8)
        local maxN = readU32At(rd + o + 12)
        if ptrOk(dataArr) and num ~= nil and num >= 1 and num <= K.MAX_LODS
            and maxN ~= nil and maxN >= num and maxN <= K.MAX_LODS + 4 then
            local lod0 = readPtrAt(dataArr)           -- TIndirectArray stores T* elements
            if ptrOk(lod0) then
                local rec = findPositionBuffer(lod0)
                if rec ~= nil then
                    rec.rdOff = o
                    rec.lodCount = num
                    rec.lod0 = lod0
                    return rec
                end
            end
        end
        o = o + 8
    end
    return nil
end

-- Walk the USkeletalMesh (anchor addr) for the FSkeletalMeshRenderData pointer that leads to a valid
-- position buffer. Scans the first SMESH_WINDOW bytes as 8-byte slots; returns the resolved record
-- (with rdPtr / smeshOff) or nil. A "dataNull" record (GPU-only) is accepted as the answer too, so a
-- stripped CPU copy is reported rather than looping.
local function resolveMesh(anchor)
    local o = 0
    local fallback = nil
    while o <= K.SMESH_WINDOW do
        local rd = readPtrAt(anchor + o)
        if ptrOk(rd) then
            local rec = resolveRenderData(rd)
            if rec ~= nil then
                rec.rdPtr = rd
                rec.smeshOff = o
                if not rec.dataNull then
                    return rec
                elseif fallback == nil then
                    fallback = rec
                end
            end
        end
        o = o + 8
    end
    return fallback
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

local function appendProbe(entry)
    S.probeLines = S.probeLines or {}
    S.probeLines[#S.probeLines + 1] = entry
    pcall(writeFile, "mesh_probe.txt",
        "[AbsruMeshDump] probe  at=" .. stampNow() .. "\n"
        .. "regions=" .. tostring(S.scanRegions and #S.scanRegions or 0)
        .. " meshes_seen=" .. tostring(#S.probeLines) .. " captured=" .. tostring(S.captured) .. "\n\n"
        .. table.concat(S.probeLines, "\n") .. "\n")
end

-- Stream NumVertices * FVector3f from posData into an OBJ (positions only) + a raw .bin, frame-budgeted.
-- Returns true when the file is fully written, false to resume next tick.
local function streamStep(job)
    local deadline = nowMs() + S.scanBudgetMs
    local rec = job.rec
    local n = rec.numVerts
    while job.vi < n do
        local remaining = n - job.vi
        local take = math.min(remaining, K.READ_VERTS)
        local bytes = take * K.POS_STRIDE
        local got = readChunk(rec.posData + job.vi * K.POS_STRIDE, bytes)
        local haveVerts = floor(got / K.POS_STRIDE)
        if haveVerts <= 0 then
            job.short = true
            break
        end
        local fp = S.ffi.cast("float*", S.scanBuf)
        local objParts = job.objParts
        for i = 0, haveVerts - 1 do
            objParts[#objParts + 1] = format("v %.5f %.5f %.5f",
                tonumber(fp[i * 3]), tonumber(fp[i * 3 + 1]), tonumber(fp[i * 3 + 2]))
        end
        job.binParts[#job.binParts + 1] = S.ffi.string(S.scanBuf, haveVerts * K.POS_STRIDE)
        job.vi = job.vi + haveVerts
        if haveVerts < take then
            job.short = true
            break
        end
        if nowMs() >= deadline then
            return false
        end
    end
    -- finalize
    local safe = safeName(job.name)
    local header = table.concat({
        "# AbsoluteRU TASK-059 render-geometry dump: " .. tostring(job.name),
        "# source: FSkeletalMeshLODRenderData[0].PositionVertexBuffer (live memory, render buffer)",
        "# Unreal units (cm), Z up, left-handed; positions only (no faces/normals)",
        "# vertices=" .. tostring(job.vi) .. "/" .. tostring(n)
            .. (job.short and " (SHORT: buffer ended early)" or ""),
        "o " .. safe,
    }, "\n")
    pcall(writeFile, safe .. ".obj", header .. "\n" .. table.concat(job.objParts, "\n") .. "\n")
    pcall(writeFile, safe .. ".bin", table.concat(job.binParts))
    return true
end

-- Resolve one mesh's geometry and, if positions are readable, start streaming it. Records a probe
-- line in every case (success, GPU-only, or unresolved). Returns "stream" (job started), "done"
-- (nothing to stream -> move on), or a job set in S.job.
local function beginMesh(entry)
    local addr, via, raw = rawAddr(entry.mesh)
    local head = "MESH " .. tostring(entry.name) .. "  class=" .. tostring(className(entry.mesh))
        .. "  addr=" .. (addr ~= nil and format("0x%X", addr) or "nil") .. " via=" .. tostring(via)
    if addr == nil then
        appendProbe(head .. "\n  -> no raw address from slua (raw=" .. tostring(raw and tostring(raw):sub(1, 80)) .. ")")
        return "done"
    end
    local rec = resolveMesh(addr)
    if rec == nil then
        appendProbe(head .. "\n  -> FSkeletalMeshRenderData/position buffer NOT resolved"
            .. " (scanned " .. tostring(K.SMESH_WINDOW) .. " b; offsets unknown or geometry not resident)")
        return "done"
    end
    local detail = format("\n  rd=0x%X(+0x%X)  lodCount=%d  lod0=0x%X  posBufSig=+0x%X"
        .. "\n  NumVertices=%d  Data=0x%X  VertexData=0x%X  Stride=%d",
        rec.rdPtr, rec.smeshOff, rec.lodCount, rec.lod0, rec.sigOff,
        rec.numVerts, rec.posData, rec.vertexDataPtr or 0, K.POS_STRIDE)
    if rec.dataNull then
        appendProbe(head .. detail
            .. "\n  -> CPU COPY STRIPPED: position Data pointer is null => GPU-only buffer."
            .. "\n     Render-buffer positions are NOT CPU-readable for this mesh; only a GPU readback"
            .. "\n     (e.g. RenderDoc capture) could recover them.")
        return "done"
    end
    appendProbe(head .. detail .. "\n  bbox " .. bbLine(rec.bbox)
        .. "\n  first verts: " .. (function()
            local p = {}
            for _, v in ipairs(rec.bbox.first) do p[#p + 1] = format("(%.1f,%.1f,%.1f)", v.x, v.y, v.z) end
            return table.concat(p, " ")
        end)()
        .. "\n  -> CPU copy present; streaming " .. tostring(rec.numVerts) .. " positions to "
        .. safeName(entry.name) .. ".obj/.bin")
    S.job = { name = entry.name, rec = rec, vi = 0, objParts = {}, binParts = {}, short = false }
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
            local doneStreaming = streamStep(S.job)
            if doneStreaming then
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
    S.setupDone = true
    pcall(writeFile, "mesh_setup.txt", "[AbsruMeshDump] setup ok regions="
        .. tostring(#combined) .. " (priv=" .. tostring(#private) .. " mapped="
        .. tostring(#S.mappedRegions) .. " image=" .. tostring(#image) .. ") at=" .. stampNow() .. "\n")
    return true
end
S.ensureSetup = ensureSetup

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
    -- FSkeletalMeshLODRenderData: [0..16) RenderSections TArray (unused), then the position buffer:
    --   at +0x20: VertexData(ptr) at +0x20, Data(ptr) at +0x28, Stride(u32) at +0x30, NumVertices at +0x34
    local lod0 = alloc(0x200)
    wptr(lod0, 0x20, A(posBuf))         -- VertexData (non-null)
    wptr(lod0, 0x28, A(posBuf))         -- Data
    wu32(lod0, 0x30, 12)                -- Stride
    wu32(lod0, 0x34, N)                 -- NumVertices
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
    local rec = resolveMesh(A(mesh))
    return {
        ok = rec ~= nil and not rec.dataNull,
        numVerts = rec and rec.numVerts,
        dataNull = rec and rec.dataNull,
        bboxDiag = rec and rec.bbox and rec.bbox.diag,
        smeshOff = rec and rec.smeshOff,
        rdOff = rec and rec.rdOff,
        sigOff = rec and rec.sigOff,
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
    S.previewClasses = type(df.MeshPreviewClasses) == "table" and df.MeshPreviewClasses
        or { "BP_LocalCharacter_C" }
    S.seen, S.capturedNames = {}, {}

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
