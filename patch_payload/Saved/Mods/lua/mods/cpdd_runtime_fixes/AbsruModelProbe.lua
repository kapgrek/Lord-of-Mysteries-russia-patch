-- AbsoluteRU model probe from game memory (TASK-050, docs/tasks/TASK-050-model-probe.md).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and a non-empty ModelExport table, after
-- AbsruDiagnostics has started (its JSON encoder is reused).
-- Once per session: a timer waits for the player (Game.me), then after
-- ModelExport.DelaySec runs one stage per tick: api, actor, components,
-- skeleton, geometry, done. Output goes to Saved/Mods/logs/model/ (fallback
-- logs/model-*): probe_model.json (rewritten before and after every stage and
-- before every mesh copy, so a crash shows where it happened), components.json,
-- skeleton.json, meshes/<component>.obj and one "[AbsruModel] probe" line in
-- C7.log. Every engine call is protected; nothing is written to the game.
--
-- Geometry: GeometryScript copies a mesh into a UDynamicMesh (CopyMeshFromSkeletalMesh,
-- CopyMeshFromComponent, CopyMeshFromStaticMesh) or KismetProceduralMeshLibrary reads
-- a StaticMesh section. Cooked meshes without CPU access may come back empty: the
-- probe records every attempt. OBJ coordinates are raw Unreal units (cm, Z up,
-- left-handed); vt is (u, 1 - v).
--
-- Textures (TASK-051, ModelExport.Textures = true): a "textures" stage before
-- geometry exports every unique effective texture of the material slots to
-- textures/<name>.png (render target of the texture's size and colour space,
-- MipWaitMs after SetForceMipLevelsToBeResident), textures.json,
-- materials_index.json and one "[AbsruModel] textures" line. GeometryMeshes = 0
-- skips the geometry stage.
--
-- Wardrobe (TASK-052, ModelExport.Wardrobe = true): no one-shot probe; every costume
-- shown while Fashion_Main_Panel is open goes to wardrobe/<costume>/ (see the
-- "Wardrobe" section below).

local U = require("mods.cpdd_runtime_fixes.AbsruExportUtil")
local get, callMethod, importSafe, clip = U.get, U.callMethod, U.importSafe, U.clip
local objectPath, objectName, className, describe = U.objectPath, U.objectName, U.className, U.describe
local count, item, metaKeys, eachPair = U.count, U.item, U.metaKeys, U.eachPair
local warn, nowMs, stamp, safeName = U.warn, U.nowMs, U.stamp, U.safeName
local materialParams, textureSize = U.materialParams, U.textureSize
local unpack = unpack or table.unpack

local M = {}

-- Constants live in one table: the main chunk stays far below 200 locals (VerifyPatch.ps1).
local K = {
    WAIT_SEC = 2,            -- player poll
    WAIT_TRIES = 900,        -- 30 min without Game.me -> give up
    STAGE_SEC = 0.25,        -- between stages
    STEP_SEC = 0.05,         -- between geometry sub-steps
    ERRORS_LOGGED = 3,
    ERRORS_MAX = 200,
    KEYS_MAX = 200,
    OWNERS_MAX = 20,
    COMPONENTS_MAX = 64,
    BONES_MAX = 2000,
    NAMES_MAX = 500,
    WEIGHT_SAMPLE = 100,
    WEIGHT_DETAIL = 5,
    MESSAGES_MAX = 10,
    VERTS_MAX = 300000,
    BYTES_MAX = 64 * 1048576,
    MATCH_CM = 300,          -- actor location vs Game.me location
    CHAIN_MAX = 4,           -- MID -> MIC -> ... -> Material
    PATTERN_CALLS_MAX = 10,
    ITEMS_PER_CHECK = 256,
    RTS_COMPONENT = 2,
    LOD_MAX_AVAILABLE = 0,
    LOD_RENDER_DATA = 3,
    TEX_FILES_MAX = 300,     -- textures stage ceiling (TASK-051)
    TEX_MB_MAX = 400,        -- uncompressed RGBA
    TEX_GRID = 4,            -- readPixels grid after each export
    TEX_FLAT_SIDE = 64,      -- one colour on a larger texture -> flat = true
    TEX_SAVE_EVERY = 10,     -- textures.json rewrite period (exports)
}

-- { key in P.lib, class, methods recorded by the api stage }
K.API = {
    { "SMF", "GeometryScriptLibrary_StaticMeshFunctions",
        { "CopyMeshFromStaticMesh", "CopyMeshFromSkeletalMesh", "CopyMeshToStaticMesh" } },
    { "SkMF", "GeometryScriptLibrary_SkeletalMeshFunctions",
        { "CopyMeshFromSkeletalMesh", "GetBoneInfo", "GetRootBoneName", "GetNumBones" } },
    { "Scene", "GeometryScriptLibrary_SceneUtilityFunctions", { "CopyMeshFromComponent" } },
    { "Q", "GeometryScriptLibrary_MeshQueryFunctions", {
        "GetVertexCount", "GetNumTriangleIDs", "GetAllVertexPositions", "GetAllTriangleIndices",
        "GetAllTriangleIDs", "GetTriangleIndices", "GetVertexPosition", "GetTriangleUVs", "GetNumUVSets",
        "GetTriangleNormals", "GetTriangleNormalTangents", "GetTriangleMaterialID", "GetMeshInfoString" } },
    { "List", "GeometryScriptLibrary_ListUtilityFunctions", {
        "ConvertVectorListToArray", "ConvertIndexListToArray", "ConvertTriangleListToArray",
        "ConvertUVListToArray", "GetVectorListLength" } },
    { "W", "GeometryScriptLibrary_MeshBoneWeightFunctions", { "MeshHasBoneWeights", "GetVertexBoneWeights" } },
    { "Mat", "GeometryScriptLibrary_MeshMaterialFunctions",
        { "GetAllTriangleMaterialIDs", "GetTriangleMaterialID", "GetMaxMaterialID" } },
    { "UV", "GeometryScriptLibrary_MeshUVFunctions", { "GetMeshPerVertexUVs" } },
    { "Nrm", "GeometryScriptLibrary_MeshNormalsFunctions", { "GetMeshPerVertexNormals" } },
    { "Proc", "KismetProceduralMeshLibrary",
        { "GetSectionFromStaticMesh", "CopyProceduralMeshFromStaticMeshComponent" } },
    { "DynamicMesh", "DynamicMesh", { "Reset", "GetTriangleCount" } },
    { "Debug", "GeometryScriptDebug", {} },
    { "Statics", "GameplayStatics", { "GetPlayerCharacter", "GetPlayerPawn", "GetPlayerController" } },
    { "SkelComp", "SkeletalMeshComponent", {
        "GetNumBones", "GetBoneName", "GetParentBone", "GetSocketTransform", "GetRefPosePosition",
        "GetAllSocketNames", "GetSkeletalMeshAsset", "GetAnimInstance", "GetMaterialSlotNames" } },
    { "SkinnedComp", "SkinnedMeshComponent", { "GetNumBones", "GetBoneName", "GetRefPosePosition", "GetSkinnedAsset" } },
    { "StaticComp", "StaticMeshComponent", { "GetStaticMesh", "GetMaterial", "GetNumMaterials" } },
    { "GroomComp", "GroomComponent", {} },
    { "ChildActorComp", "ChildActorComponent", { "GetChildActor" } },
}
K.STRUCTS = {
    "GeometryScriptMeshReadLOD", "GeometryScriptCopyMeshFromAssetOptions",
    "GeometryScriptCopyMeshFromComponentOptions", "GeometryScriptVectorList", "GeometryScriptTriangleList",
    "GeometryScriptUVList", "GeometryScriptIndexList", "GeometryScriptBoneWeightProfile", "Transform",
}
K.COMPONENT_CLASSES = { "SkeletalMeshComponent", "StaticMeshComponent", "GroomComponent" }
K.ACTOR_FIELDS = { "Actor", "actor", "CppActor", "RootActor", "OwnerActor", "Owner", "Avatar", "Character", "Pawn" }
K.ACTOR_METHODS = {
    "GetActor", "GetOwnerActor", "GetCharacter", "GetPawn", "GetActorObject",
    "KAPI_GetActor", "KAPI_GetOwnerActor", "KAPI_Actor_GetActor",
}
-- Getters with these words are not actor getters (or need arguments).
K.ACTOR_SKIP = {
    "Component", "Location", "Rotation", "Transform", "Scale", "Velocity", "By", "Set", "Attach",
    "Distance", "Forward", "Bound", "Socket", "Bone", "Tag", "Class", "Name", "Num", "Count",
}
K.HEAD_WORDS = { "head", "hair", "face", "tou", "lian", "fa_" }
K.BODY_WORDS = { "body", "shen", "torso" }

local cfg = {
    DelaySec = 10, GeometryMeshes = 1, FrameBudgetMs = 4, Textures = false, MipWaitMs = 3000,
    -- Wardrobe mode (TASK-052)
    Wardrobe = false, WardrobePanels = { "Fashion_Main_Panel" }, ScanSec = 1, StableSec = 2,
    -- TASK-054: MaxMB counts uncompressed RGBA (w*h*4); real PNG on disk is ~half of it
    MaxFiles = 10000, MaxMB = 16000,
    -- TASK-053: the wardrobe preview actor classes (one "preview slot")
    PreviewClasses = { "BP_LocalCharacter_C" },
}
local S = { started = false, disabled = false, errors = {}, errorTotal = 0, P = nil }

local function disable(reason)
    S.disabled = true
    warn("[AbsruModel] disabled: " .. tostring(reason))
    return false
end

local function noteError(stage, err)
    S.errors[stage] = (S.errors[stage] or 0) + 1
    S.errorTotal = S.errorTotal + 1
    if S.errors[stage] <= K.ERRORS_LOGGED then
        warn("[AbsruModel] error stage=" .. tostring(stage) .. ": " .. tostring(err))
    end
    if S.errorTotal >= K.ERRORS_MAX and not S.disabled then
        disable("too many errors (" .. tostring(S.errorTotal) .. ")")
    end
end

local function arr(values)
    values = values or {}
    local mark = S.diag and S.diag.JsonArray
    if type(mark) == "function" then
        return mark(values)
    end
    return values
end

-- Files -------------------------------------------------------------------------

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

-- name may hold one sub-folder ("meshes/x.obj"). When SaveStringContentToFile
-- does not create it, the file is written as "meshes+x.obj" (ModelExport.ps1 restores it).
local function writeText(name, content)
    local path = S.dir .. S.prefix .. name
    local ok, result = pcall(S.save, content, path)
    if ok and result ~= false and name:find("/", 1, true) and fileExists(path) == false then
        path = S.dir .. S.prefix .. name:gsub("/", "+")
        ok, result = pcall(S.save, content, path)
    end
    if not ok or result == false then
        noteError("io", ok and "write returned false" or result)
        return nil
    end
    return path
end

local function writeJson(name, value)
    local ok, content = pcall(S.encode, value)
    if not ok then
        noteError("encode", content)
        return nil
    end
    return writeText(name, content)
end

local function writeProbe()
    local P = S.P
    if P ~= nil then
        writeJson("probe_model.json", P.result)
    end
end

-- Engine helpers ----------------------------------------------------------------

-- quiet: do not count a failure (Game.NewUIManager does not exist yet while Init.lua loads).
local function schedule(delay, step, quiet)
    local manager = nil
    pcall(function() manager = Game and Game.NewUIManager end)
    local addTimer = get(manager, "AddTimerWithFunction")
    local ok, result = false, "AddTimerWithFunction unavailable"
    if type(addTimer) == "function" then
        ok, result = pcall(addTimer, manager, delay, 1, function()
            local stepOk, err = pcall(step)
            if not stepOk then
                noteError("tick", err)
            end
        end)
    end
    if not ok or result == false then
        if not quiet then
            noteError("timer", result)
        end
        return false
    end
    return true
end

local function pack(...)
    return { n = select("#", ...), ... }
end

local function readXYZ(v)
    return v.X, v.Y, v.Z
end

local function readXYZW(v)
    return v.X, v.Y, v.Z, v.W
end

local function readXY(v)
    return v.X, v.Y
end

local function vec3(v)
    if v == nil then
        return nil
    end
    local ok, x, y, z = pcall(readXYZ, v)
    if ok and type(x) == "number" then
        return { x = x, y = y, z = z }
    end
    return nil
end

local function quat(v)
    if v == nil then
        return nil
    end
    local ok, x, y, z, w = pcall(readXYZW, v)
    if ok and type(x) == "number" then
        return { x = x, y = y, z = z, w = w }
    end
    return nil
end

local function transformView(t)
    if t == nil then
        return nil
    end
    local out = {
        t = vec3(get(t, "Translation")), r = quat(get(t, "Rotation")), s = vec3(get(t, "Scale3D")),
    }
    if out.t == nil then
        local _, location = callMethod(t, "GetLocation")
        local _, rotation = callMethod(t, "GetRotation")
        local _, scale = callMethod(t, "GetScale3D")
        out.t, out.r, out.s = vec3(location), quat(rotation), vec3(scale)
    end
    if out.t == nil then
        return describe(t)
    end
    return out
end

local function nameText(value)
    if value == nil then
        return nil
    end
    local ok, text = pcall(tostring, value)
    return ok and text or nil
end

local function isArrayLike(value)
    local kind = type(value)
    if kind == "table" then
        return value[1] ~= nil or next(value) == nil
    end
    return kind == "userdata" and type(get(value, "Num")) == "function"
end

-- A TArray / Lua array as a Lua list (at most limit items).
local function listOf(value, limit)
    local out = {}
    local n = math.min(count(value), limit or K.NAMES_MAX)
    for index = 0, n - 1 do
        out[#out + 1] = item(value, index)
    end
    return out
end

-- The first returned value (after pcall's ok) that is array-like and not skip.
local function pickArray(results, skip)
    for index = 2, results.n do
        local value = results[index]
        if value ~= nil and value ~= skip and isArrayLike(value) then
            return value
        end
    end
    return nil
end

-- The first returned struct (no GetPathName, not a number/boolean) other than skip.
local function pickStruct(results, skip)
    for index = 2, results.n do
        local value = results[index]
        local kind = type(value)
        if value ~= nil and value ~= skip and (kind == "table" or kind == "userdata") and objectPath(value) == nil then
            return value
        end
    end
    return nil
end

local function firstNumber(results)
    for index = 2, results.n do
        if type(results[index]) == "number" then
            return results[index]
        end
    end
    return nil
end

local function describeReturns(results)
    local out = {}
    for index = 2, math.min(results.n, 7) do
        out[#out + 1] = describe(results[index])
    end
    return arr(out)
end

-- slua out parameters need struct instances (TASK-018: the type itself fails).
local function newStruct(name)
    local tried = {}
    for _, attempt in ipairs({
        { name .. "()", function() return import(name)() end },
        { "F" .. name .. "()", function() return import("F" .. name)() end },
        { name .. ".new()", function() return import(name).new() end },
        { "_G.F" .. name .. "()", function() return rawget(_G, "F" .. name)() end },
    }) do
        local ok, value = pcall(attempt[2])
        if ok and value ~= nil then
            return value, attempt[1]
        end
        tried[#tried + 1] = attempt[1] .. ": " .. (ok and "nil" or clip(value))
    end
    return nil, table.concat(tried, "; ")
end

local function newObject(name, outer)
    local class = importSafe(name) or importSafe("U" .. name)
    if class == nil then
        return nil, "class " .. name .. " unavailable"
    end
    local manager = nil
    pcall(function() manager = Game and Game.ObjectActorManager end)
    local ok, object = callMethod(manager, "KGNewObject", class, outer, true)
    if ok and object ~= nil then
        return object, "KGNewObject"
    end
    local globalNew = rawget(_G, "NewObject")
    if type(globalNew) == "function" then
        local okNew, result = pcall(globalNew, class, outer)
        if okNew and result ~= nil then
            return result, "NewObject"
        end
    end
    return nil, "no factory created " .. name
end

local function objectByID(id)
    local manager = nil
    pcall(function() manager = Game and Game.ObjectActorManager end)
    if manager == nil then
        manager = importSafe("KGObjectActorManager")
    end
    local getter = get(manager, "GetObjectByID")
    if type(getter) ~= "function" then
        return nil, "GetObjectByID unavailable"
    end
    local ok, object = pcall(getter, id)
    if ok and object ~= nil then
        return object
    end
    ok, object = pcall(getter, manager, id)
    if ok then
        return object
    end
    return nil, clip(object)
end

local function isActor(value)
    return value ~= nil and type(get(value, "K2_GetActorLocation")) == "function"
end

local function hasWord(text, words)
    local lower = tostring(text or ""):lower()
    for _, word in ipairs(words) do
        if lower:find(word, 1, true) then
            return true
        end
    end
    return false
end

-- Stages -----------------------------------------------------------------------

local STAGES = {}

STAGES[#STAGES + 1] = { "api", function(P, R)
    R.api, R.structs = {}, {}
    for _, entry in ipairs(K.API) do
        local lib = importSafe(entry[2]) or importSafe("U" .. entry[2])
        local view = { imported = lib ~= nil, type = type(lib), methods = {} }
        for _, method in ipairs(entry[3]) do
            view.methods[method] = type(get(lib, method))
        end
        R.api[entry[2]] = view
        P.lib[entry[1]] = lib
    end
    for _, name in ipairs(K.STRUCTS) do
        local value, via = newStruct(name)
        R.structs[name] = value ~= nil and ("ok " .. via) or via
    end
    local L = P.lib
    P.copySkel = (type(get(L.SMF, "CopyMeshFromSkeletalMesh")) == "function" and L.SMF)
        or (type(get(L.SkMF, "CopyMeshFromSkeletalMesh")) == "function" and L.SkMF) or nil
    P.gs = type(get(L.Q, "GetVertexCount")) == "function" and L.DynamicMesh ~= nil
        and (P.copySkel ~= nil or type(get(L.Scene, "CopyMeshFromComponent")) == "function"
            or type(get(L.SMF, "CopyMeshFromStaticMesh")) == "function")
    R.gs = P.gs and "ok" or "missing"
    return true
end }

STAGES[#STAGES + 1] = { "actor", function(P, R)
    local me = nil
    pcall(function() me = Game and Game.me end)
    local cpp = get(me, "CppEntity")
    local A = { tries = {} }
    R.actor = A
    if type(GetContextObject) == "function" then
        local ok, value = pcall(GetContextObject)
        P.ctx = ok and value or nil
    end
    A.context = describe(P.ctx)

    local okLoc, lx, ly, lz = false, nil, nil, nil
    local locResults = pack(pcall(function() return cpp:KAPI_GetLocation() end))
    if locResults[1] then
        if type(locResults[2]) == "number" then
            okLoc, lx, ly, lz = true, locResults[2], locResults[3], locResults[4]
        else
            local v = vec3(locResults[2])
            if v ~= nil then
                okLoc, lx, ly, lz = true, v.x, v.y, v.z
            end
        end
    end
    A.entity_location = okLoc and { x = lx, y = ly, z = lz } or clip(locResults[2])

    local candidates = {}
    local function consider(via, make)
        local ok, value = pcall(make)
        local try = { via = via }
        A.tries[#A.tries + 1] = try
        if not ok then
            try.result = clip(value)
            return
        end
        if type(value) == "number" then
            local object, err = objectByID(value)
            try.id = value
            value = object
            if object == nil then
                try.result = "id: " .. tostring(err)
                return
            end
        end
        if not isActor(value) then
            try.result = value == nil and "nil" or ("not actor: " .. clip(tostring(describe(value))))
            return
        end
        local okA, location = callMethod(value, "K2_GetActorLocation")
        local v = okA and vec3(location) or nil
        try.result, try.class, try.path = "actor", className(value), objectPath(value)
        try.location = v
        if v ~= nil and okLoc then
            try.dist = math.sqrt((v.x - lx) ^ 2 + (v.y - ly) ^ 2 + (v.z - lz) ^ 2)
        end
        candidates[#candidates + 1] = { actor = value, via = via, dist = try.dist }
    end

    local statics = P.lib.Statics
    consider("GameplayStatics.GetPlayerCharacter", function() return statics.GetPlayerCharacter(P.ctx, 0) end)
    consider("GameplayStatics.GetPlayerPawn", function() return statics.GetPlayerPawn(P.ctx, 0) end)
    consider("GameplayStatics.GetPlayerController:K2_GetPawn", function()
        return statics.GetPlayerController(P.ctx, 0):K2_GetPawn()
    end)
    for _, owner in ipairs({ { "me", me }, { "CppEntity", cpp } }) do
        for _, field in ipairs(K.ACTOR_FIELDS) do
            local value = get(owner[2], field)
            if value ~= nil and type(value) ~= "function" then
                consider(owner[1] .. "." .. field, function() return value end)
            end
        end
        for _, method in ipairs(K.ACTOR_METHODS) do
            if type(get(owner[2], method)) == "function" then
                consider(owner[1] .. ":" .. method, function() return owner[2][method](owner[2]) end)
            end
        end
    end
    consider("KAPI_Actor_GetComponentByClass(SkeletalMeshComponent):GetOwner", function()
        local id = cpp:KAPI_Actor_GetComponentByClass(P.lib.SkelComp)
        local component = objectByID(id)
        return component:GetOwner()
    end)

    -- Key lists of Game.me / CppEntity (UPROPERTYs are not listed by slua metatables).
    A.me_keys, A.cpp_keys, A.me_pairs = arr(metaKeys(me)), arr(metaKeys(cpp)), {}
    local pairKeys = {}
    A.me_pairs_error = eachPair(me, K.KEYS_MAX, function(key)
        pairKeys[#pairKeys + 1] = tostring(key)
    end)
    table.sort(pairKeys)
    A.me_pairs = arr(pairKeys)

    local verified = false
    for _, c in ipairs(candidates) do
        if c.dist ~= nil and c.dist <= K.MATCH_CM then
            verified = true
        end
    end
    if not verified then
        -- Pattern getters (no arguments) and *ActorID* fields, at most PATTERN_CALLS_MAX calls.
        local calls = 0
        for _, owner in ipairs({ { "me", me, A.me_keys }, { "CppEntity", cpp, A.cpp_keys }, { "me", me, A.me_pairs } }) do
            for _, key in ipairs(owner[3]) do
                local name = tostring(key):gsub("^get:", "")
                local value = get(owner[2], name)
                if calls < K.PATTERN_CALLS_MAX and name:find("Actor", 1, true) then
                    local skip = false
                    for _, word in ipairs(K.ACTOR_SKIP) do
                        if name:find(word, 1, true) then
                            skip = true
                        end
                    end
                    if type(value) == "function" and not skip and (name:find("^Get") or name:find("^KAPI_.*Get")) then
                        calls = calls + 1
                        consider(owner[1] .. ":" .. name .. "()", function() return value(owner[2]) end)
                    elseif type(value) == "number" and (name:find("ID") or name:find("Id")) then
                        calls = calls + 1
                        consider(owner[1] .. "." .. name .. "->GetObjectByID", function() return value end)
                    end
                end
            end
        end
    end

    local best = nil
    for _, c in ipairs(candidates) do
        if c.dist ~= nil and c.dist <= K.MATCH_CM and (best == nil or best.dist == nil or c.dist < best.dist) then
            best = c
        end
    end
    if best == nil then
        best = candidates[1]
    end
    if best == nil then
        A.found = false
        return false
    end
    P.actor = best.actor
    P.ctx = P.ctx or best.actor
    A.found, A.via, A.verified = true, best.via, best.dist ~= nil and best.dist <= K.MATCH_CM
    A.class, A.path = className(best.actor), objectPath(best.actor)
    R.actor_class, R.actor_via = A.class, A.via

    -- Attached actors (weapon, accessories): out array or return value.
    local attached = nil
    for _, args in ipairs({ {}, { {}, true }, { {} } }) do
        local results = pack(pcall(best.actor.GetAttachedActors, best.actor, unpack(args)))
        if results[1] then
            attached = pickArray(results) or attached
            if attached ~= nil and count(attached) > 0 then
                break
            end
        end
    end
    P.owners = { best.actor }
    A.attached = {}
    for _, actor in ipairs(listOf(attached, K.OWNERS_MAX)) do
        A.attached[#A.attached + 1] = { class = className(actor), path = objectPath(actor) }
        if isActor(actor) and actor ~= best.actor then
            P.owners[#P.owners + 1] = actor
        end
    end
    A.attached = arr(A.attached)
    return true
end }

-- Components -------------------------------------------------------------------

local function textureView(texture)
    local w, h = textureSize(texture)
    return {
        path = objectPath(texture), w = w, h = h, srgb = get(texture, "SRGB"),
        compression = describe(get(texture, "CompressionSettings")),
    }
end

local function materialChain(material)
    local chain = {}
    local current = material
    for _ = 1, K.CHAIN_MAX do
        if current == nil or objectPath(current) == nil then
            break
        end
        local entry = { path = objectPath(current), class = className(current), scalar = {}, vector = {}, texture = {} }
        materialParams(current, function(field, name, value)
            if field == "ScalarParameterValues" then
                entry.scalar[name] = type(value) == "number" and value or describe(value)
            elseif field == "VectorParameterValues" then
                entry.vector[name] = describe(value)
            elseif value ~= nil then
                entry.texture[name] = textureView(value)
            end
        end)
        chain[#chain + 1] = entry
        current = get(current, "Parent")
    end
    return arr(chain)
end

local function weakName(value)
    if value == nil then
        return nil
    end
    local name = objectName(value)
    if name == nil then
        local ok, target = callMethod(value, "Get")
        name = ok and objectName(target) or nil
    end
    return name
end

local function firstValue(owner, fields, methods)
    for _, field in ipairs(fields) do
        local value = get(owner, field)
        if value ~= nil and type(value) ~= "function" and objectPath(value) ~= nil then
            return value, field
        end
    end
    for _, method in ipairs(methods) do
        local ok, value = callMethod(owner, method)
        if ok and value ~= nil then
            return value, method .. "()"
        end
    end
    return nil, nil
end

local function namesOf(value)
    local out = {}
    for _, name in ipairs(listOf(value, K.NAMES_MAX)) do
        out[#out + 1] = nameText(objectName(name) or name)
    end
    return arr(out)
end

local function boundsView(bounds)
    if bounds == nil then
        return nil
    end
    return {
        origin = vec3(get(bounds, "Origin")), extent = vec3(get(bounds, "BoxExtent")),
        radius = get(bounds, "SphereRadius"),
    }
end

local function assetInfo(asset, kind)
    local info = { path = objectPath(asset), name = objectName(asset), class = className(asset) }
    local okLod, lods = callMethod(asset, "GetNumLODs")
    if not okLod then
        okLod, lods = callMethod(asset, "GetLODNum")
    end
    info.lods = okLod and lods or nil
    local okBounds, bounds = callMethod(asset, "GetBounds")
    info.bounds = okBounds and boundsView(bounds) or nil
    local okImported, imported = callMethod(asset, "GetImportedBounds")
    info.imported_bounds = okImported and boundsView(imported) or nil
    if kind == "static" then
        local okV, verts = callMethod(asset, "GetNumVertices", 0)
        local okT, tris = callMethod(asset, "GetNumTriangles", 0)
        local okS, sections = callMethod(asset, "GetNumSections", 0)
        info.verts = okV and tonumber(verts) or nil
        info.tris = okT and tonumber(tris) or nil
        info.sections = okS and tonumber(sections) or nil
        info.allow_cpu_access = get(asset, "bAllowCPUAccess")
    elseif kind == "skeletal" then
        local skeleton = firstValue(asset, { "Skeleton" }, { "GetSkeleton" })
        info.skeleton = objectPath(skeleton)
        local morphs = nil
        for _, method in ipairs({ "K2_GetAllMorphTargetNames", "GetAllMorphTargetNames" }) do
            local ok, names = callMethod(asset, method)
            if ok and names ~= nil then
                morphs, info.morphs_via = names, method
                break
            end
        end
        if morphs == nil then
            morphs = get(asset, "MorphTargets")
            info.morphs_via = morphs ~= nil and "MorphTargets" or "none"
        end
        info.morph_count = count(morphs)
        info.morphs = namesOf(morphs)
        local physics = firstValue(asset, { "PhysicsAsset" }, { "GetPhysicsAsset" })
        info.physics = objectPath(physics)
    elseif kind == "groom" then
        info.note = "groom: path only"
    end
    return info
end

local function componentKind(component, classHint)
    local class = tostring(classHint or className(component) or "")
    if class:find("Groom", 1, true) then
        return "groom"
    elseif type(get(component, "GetStaticMesh")) == "function" and not class:find("Skel", 1, true) then
        return "static"
    elseif type(get(component, "GetNumBones")) == "function" then
        return "skeletal"
    end
    return nil
end

local function componentInfo(component, kind, owner)
    local rec = {
        name = objectName(component), class = className(component), path = objectPath(component), kind = kind,
        owner = objectName(owner),
    }
    local okVisible, visible = callMethod(component, "IsVisible")
    rec.visible = okVisible and visible or nil
    rec.hidden_in_game = get(component, "bHiddenInGame")
    local okParent, parent = callMethod(component, "GetAttachParent")
    rec.attach_parent = okParent and objectName(parent) or nil
    local okSocket, socket = callMethod(component, "GetAttachSocketName")
    rec.attach_socket = okSocket and nameText(socket) or nil
    rec.relative = {
        location = vec3(get(component, "RelativeLocation")), rotation = describe(get(component, "RelativeRotation")),
        scale = vec3(get(component, "RelativeScale3D")),
    }
    local asset, via = nil, nil
    if kind == "skeletal" then
        asset, via = firstValue(component, { "SkeletalMesh", "SkinnedAsset", "SkeletalMeshAsset" },
            { "GetSkeletalMeshAsset", "GetSkinnedAsset" })
        rec.leader = weakName(get(component, "LeaderPoseComponent")) or weakName(get(component, "MasterPoseComponent"))
        local animClass = get(component, "AnimClass")
        rec.anim_class = objectPath(animClass) or objectName(animClass)
        local okAnim, anim = callMethod(component, "GetAnimInstance")
        rec.anim_instance = okAnim and className(anim) or nil
        rec.physics_override = objectPath(get(component, "PhysicsAssetOverride"))
        local okBones, bones = callMethod(component, "GetNumBones")
        rec.bones = okBones and tonumber(bones) or nil
    elseif kind == "static" then
        asset, via = firstValue(component, { "StaticMesh" }, { "GetStaticMesh" })
    else
        asset, via = firstValue(component, { "GroomAsset" }, { "GetGroomAsset" })
    end
    rec.asset_via = via
    rec.asset = asset ~= nil and assetInfo(asset, kind) or nil

    local okNum, num = callMethod(component, "GetNumMaterials")
    num = okNum and tonumber(num) or 0
    local okSlots, slotNames = callMethod(component, "GetMaterialSlotNames")
    local slots = okSlots and namesOf(slotNames) or arr({})
    rec.material_count, rec.slots, rec.materials = num, slots, {}
    -- mats keeps the material objects for the textures stage (TASK-051).
    local mats = {}
    for index = 0, math.min(num, 64) - 1 do
        local okMat, material = callMethod(component, "GetMaterial", index)
        rec.materials[#rec.materials + 1] = {
            index = index, slot = slots[index + 1], chain = okMat and materialChain(material) or arr({}),
        }
        if okMat and material ~= nil then
            mats[#mats + 1] = { index = index, slot = slots[index + 1], material = material }
        end
    end
    rec.materials = arr(rec.materials)
    return rec, asset, mats
end

-- Components of owners (owners[1] is the actor) -> comps ({component, asset, kind, rec,
-- name, verts, mats}) and records. queries collects one line per class query.
-- playerFallback: Game.me KAPI and root children when the class query finds nothing.
local function gatherComponents(owners, queries, playerFallback)
    local actor = owners[1]
    local seen, found = {}, {}
    local function add(component, classHint, owner, via)
        if component == nil or #found >= K.COMPONENTS_MAX then
            return
        end
        local key = objectPath(component) or tostring(component)
        if seen[key] then
            return
        end
        local kind = componentKind(component, classHint)
        if kind == nil then
            return
        end
        seen[key] = true
        found[#found + 1] = { component = component, kind = kind, owner = owner, via = via }
    end
    for _, owner in ipairs(owners) do
        for _, class in ipairs(K.COMPONENT_CLASSES) do
            local lib = importSafe(class)
            if lib ~= nil then
                local results = pack(pcall(owner.K2_GetComponentsByClass, owner, lib))
                local list = results[1] and pickArray(results) or nil
                queries[#queries + 1] = tostring(objectName(owner)) .. " " .. class .. ": "
                    .. (results[1] and tostring(count(list)) or clip(results[2]))
                for _, component in ipairs(listOf(list, K.COMPONENTS_MAX)) do
                    add(component, class, owner, "K2_GetComponentsByClass")
                end
            end
        end
    end
    local empty = #found == 0
    if empty and playerFallback then
        local me = nil
        pcall(function() me = Game and Game.me end)
        local cpp = get(me, "CppEntity")
        for _, class in ipairs(K.COMPONENT_CLASSES) do
            local lib = importSafe(class)
            local ok, id = callMethod(cpp, "KAPI_Actor_GetComponentByClass", lib)
            if ok and id ~= nil then
                add(objectByID(id), class, actor, "KAPI_Actor_GetComponentByClass")
            end
        end
    end
    if empty then
        local okRoot, root = callMethod(actor, "K2_GetRootComponent")
        if okRoot and root ~= nil then
            for _, args in ipairs({ { true }, { true, {} } }) do
                local results = pack(pcall(root.GetChildrenComponents, root, unpack(args)))
                local list = results[1] and pickArray(results) or nil
                for _, component in ipairs(listOf(list, K.COMPONENTS_MAX)) do
                    add(component, nil, actor, "GetChildrenComponents")
                end
                if list ~= nil and count(list) > 0 then
                    break
                end
            end
        end
    end
    local comps, records = {}, {}
    for _, entry in ipairs(found) do
        local ok, rec, asset, mats = pcall(componentInfo, entry.component, entry.kind, entry.owner)
        if ok then
            rec.via = entry.via
            records[#records + 1] = rec
            comps[#comps + 1] = {
                component = entry.component, asset = asset, kind = entry.kind, rec = rec, name = rec.name or "?",
                verts = rec.asset and rec.asset.verts or nil, mats = mats,
            }
        else
            noteError("components", rec)
        end
    end
    return comps, records
end

STAGES[#STAGES + 1] = { "components", function(P, R)
    if P.actor == nil then
        R.components_note = "no actor"
        return false
    end
    local queries = {}
    local records
    P.comps, records = gatherComponents(P.owners, queries, true)
    R.component_queries = arr(queries)
    R.comps = #P.comps
    writeJson("components.json", { actor = R.actor_class, components = arr(records) })
    R.components_json = "components.json"
    return #P.comps > 0
end }

-- Leader skeleton of comps -> file (bones in component space). Returns leader, bone count, skeleton path.
local function writeSkeleton(comps, file)
    local skels = {}
    local referenced = {}
    for _, c in ipairs(comps or {}) do
        if c.kind == "skeletal" then
            skels[#skels + 1] = c
            if c.rec.leader ~= nil then
                referenced[c.rec.leader] = true
            end
        end
    end
    if #skels == 0 then
        return nil
    end
    local leader = nil
    for _, c in ipairs(skels) do
        if referenced[c.name] and c.rec.leader == nil then
            leader = c
        end
    end
    if leader == nil then
        for _, c in ipairs(skels) do
            if leader == nil or (c.rec.bones or 0) > (leader.rec.bones or 0) then
                leader = c
            end
        end
    end
    local component = leader.component
    local okNum, num = callMethod(component, "GetNumBones")
    num = okNum and tonumber(num) or 0
    local bones = {}
    for index = 0, math.min(num, K.BONES_MAX) - 1 do
        local okName, name = callMethod(component, "GetBoneName", index)
        local bone = { i = index, name = okName and nameText(name) or nil }
        if okName and name ~= nil then
            local okParent, parent = callMethod(component, "GetParentBone", name)
            bone.parent = okParent and nameText(parent) or nil
            local okT, t = callMethod(component, "GetSocketTransform", name, K.RTS_COMPONENT)
            bone.component = okT and transformView(t) or nil
        end
        local okRef, ref = callMethod(component, "GetRefPosePosition", index)
        bone.ref = okRef and vec3(ref) or nil
        bones[#bones + 1] = bone
    end
    local okSockets, sockets = callMethod(component, "GetAllSocketNames")
    local leaderSkeleton = leader.rec.asset and leader.rec.asset.skeleton or nil
    local followers = {}
    for _, c in ipairs(skels) do
        if c ~= leader then
            local skeleton = c.rec.asset and c.rec.asset.skeleton or nil
            followers[#followers + 1] = {
                name = c.name, bones = c.rec.bones, leader = c.rec.leader, skeleton = skeleton,
                same_skeleton = skeleton ~= nil and skeleton == leaderSkeleton,
            }
        end
    end
    writeJson(file, {
        leader = leader.name, skeleton = leaderSkeleton, bone_count = num, space = "component (RTS_Component)",
        bones = arr(bones), sockets = okSockets and namesOf(sockets) or arr({}), followers = arr(followers),
    })
    return leader, num, leaderSkeleton
end

STAGES[#STAGES + 1] = { "skeleton", function(P, R)
    local leader, num = writeSkeleton(P.comps, "skeleton.json")
    if leader == nil then
        return false
    end
    P.leader = leader
    R.leader = leader.name
    R.skel_bones = num
    R.skeleton_json = "skeleton.json"
    return num > 0
end }

-- Geometry ---------------------------------------------------------------------

local function meshRank(c)
    local rank = 2
    if hasWord(c.name, K.HEAD_WORDS) or hasWord(c.rec.asset and c.rec.asset.name, K.HEAD_WORDS) then
        rank = 1
    elseif hasWord(c.name, K.BODY_WORDS) or hasWord(c.rec.asset and c.rec.asset.name, K.BODY_WORDS) then
        rank = 3
    end
    -- Skeletal parts (the modular costume) before static props at the same rank.
    return rank * 2 + (c.kind == "skeletal" and 0 or 1)
end

local function meshOrder(a, b)
    local ra, rb = meshRank(a), meshRank(b)
    if ra ~= rb then
        return ra < rb
    end
    local va, vb = a.verts or math.huge, b.verts or math.huge
    if va ~= vb then
        return va < vb
    end
    return tostring(a.name) < tostring(b.name)
end

local function lodStruct(lodType)
    local lod, via = newStruct("GeometryScriptMeshReadLOD")
    if lod ~= nil then
        pcall(function() lod.LODType = lodType end)
        pcall(function() lod.LODIndex = 0 end)
    end
    return lod, via
end

local function debugMessages(debug)
    local out = {}
    for _, message in ipairs(listOf(get(debug, "Messages"), K.MESSAGES_MAX)) do
        out[#out + 1] = {
            type = describe(get(message, "MessageType")), text = nameText(get(message, "Message")),
        }
    end
    return arr(out)
end

local function meshCounts(P, dm)
    local Q = P.lib.Q
    local okV, verts = pcall(Q.GetVertexCount, dm)
    local okT, tris = pcall(Q.GetNumTriangleIDs, dm)
    if not okT then
        okT, tris = callMethod(dm, "GetTriangleCount")
    end
    return okV and tonumber(verts) or nil, okT and tonumber(tris) or nil
end

-- Runs fn with each argument list until one does not raise; returns results, signature label.
local function trySignatures(fn, signatures)
    local errors = {}
    if type(fn) ~= "function" then
        return nil, "missing"
    end
    for _, signature in ipairs(signatures) do
        local results = pack(pcall(fn, unpack(signature[2], 1, signature[2].n or #signature[2])))
        if results[1] then
            return results, signature[1]
        end
        errors[#errors + 1] = signature[1] .. ": " .. clip(results[2])
    end
    return nil, table.concat(errors, "; ")
end

local function args(...)
    return { n = select("#", ...), ... }
end

-- One copy attempt into a fresh UDynamicMesh. try.kind = "dm" or "arrays".
local function copyAttempt(P, job, label)
    local c, L = job.comp, P.lib
    local try = { method = label }
    if label == "proc_section" then
        local results, sig = trySignatures(get(L.Proc, "GetSectionFromStaticMesh"), {
            { "mesh,0,0,out x5", args(c.asset, 0, 0, {}, {}, {}, {}, {}) },
            { "mesh,0,0", args(c.asset, 0, 0) },
        })
        try.signature = sig
        if results == nil then
            try.result = "fail"
            return try
        end
        local lists = {}
        for index = 2, results.n do
            if isArrayLike(results[index]) then
                lists[#lists + 1] = results[index]
            end
        end
        try.returns = describeReturns(results)
        try.kind, try.arrays = "arrays", { pos = lists[1], tris = lists[2], normals = lists[3], uvs = lists[4] }
        try.verts = count(lists[1])
        try.tris = math.floor(count(lists[2]) / 3)
        try.result = try.verts > 0 and "ok" or "empty"
        return try
    end
    local dm, dmVia = newObject("DynamicMesh", P.actor)
    try.dynamic_mesh = dmVia
    if dm == nil then
        try.result = "fail"
        return try
    end
    local debug = newObject("GeometryScriptDebug", P.actor)
    local fn, signatures = nil, nil
    if label == "skel_asset:RenderData" or label == "skel_asset:MaxAvailable" then
        local opts = newStruct("GeometryScriptCopyMeshFromAssetOptions")
        local lod = lodStruct(label == "skel_asset:RenderData" and K.LOD_RENDER_DATA or K.LOD_MAX_AVAILABLE)
        fn = get(P.copySkel, "CopyMeshFromSkeletalMesh")
        signatures = {
            { "asset,dm,opts,lod,outcome,debug", args(c.asset, dm, opts, lod, 0, debug) },
            { "asset,dm,opts,lod,outcome", args(c.asset, dm, opts, lod, 0) },
            { "asset,dm,opts,lod", args(c.asset, dm, opts, lod) },
        }
    elseif label == "static_asset:RenderData" or label == "static_asset:MaxAvailable" then
        local opts = newStruct("GeometryScriptCopyMeshFromAssetOptions")
        local lod = lodStruct(label == "static_asset:RenderData" and K.LOD_RENDER_DATA or K.LOD_MAX_AVAILABLE)
        fn = get(L.SMF, "CopyMeshFromStaticMesh")
        signatures = {
            { "asset,dm,opts,lod,outcome,debug", args(c.asset, dm, opts, lod, 0, debug) },
            { "asset,dm,opts,lod,outcome", args(c.asset, dm, opts, lod, 0) },
            { "asset,dm,opts,lod", args(c.asset, dm, opts, lod) },
        }
    else
        local opts = newStruct("GeometryScriptCopyMeshFromComponentOptions")
        local transform = newStruct("Transform")
        fn = get(L.Scene, "CopyMeshFromComponent")
        signatures = {
            { "comp,dm,opts,false,xf,outcome,debug", args(c.component, dm, opts, false, transform, 0, debug) },
            { "comp,dm,opts,false,xf,outcome", args(c.component, dm, opts, false, transform, 0) },
            { "comp,dm,opts,false", args(c.component, dm, opts, false) },
        }
    end
    local results, sig = trySignatures(fn, signatures)
    try.signature = sig
    if debug ~= nil then
        try.messages = debugMessages(debug)
    end
    if results == nil then
        try.result = "fail"
        return try
    end
    try.returns = describeReturns(results)
    try.outcome = firstNumber(results)
    try.verts, try.tris = meshCounts(P, dm)
    try.kind, try.dm = "dm", dm
    try.result = (try.verts or 0) > 0 and "ok" or "empty"
    return try
end

local function attemptsFor(P, c)
    if c.kind == "skeletal" then
        return { "skel_asset:RenderData", "skel_asset:MaxAvailable", "component" }
    end
    return { "static_asset:RenderData", "static_asset:MaxAvailable", "component", "proc_section" }
end

-- Reads one GeometryScript list into a TArray: query(dm, list, ...) then convert(list, out).
local function readList(P, query, structName, convert, queryArgs)
    local list, via = newStruct(structName)
    if list == nil then
        return nil, "struct " .. structName .. ": " .. tostring(via)
    end
    if type(query) ~= "function" or type(convert) ~= "function" then
        return nil, "missing"
    end
    local call = args(unpack(queryArgs, 1, queryArgs.n))
    for index = 1, call.n do
        if call[index] == "<list>" then
            call[index] = list
        end
    end
    local results = pack(pcall(query, unpack(call, 1, call.n)))
    if not results[1] then
        return nil, "query: " .. clip(results[2])
    end
    local filled = pickStruct(results, call[1]) or list
    for _, convertArgs in ipairs({ args(filled, {}), args(filled) }) do
        local converted = pack(pcall(convert, unpack(convertArgs, 1, convertArgs.n)))
        if converted[1] then
            local array = pickArray(converted, filled)
            if array ~= nil then
                return array, "ok"
            end
        end
    end
    return nil, "convert: no array"
end

local function fetchStep(P, G, job, name)
    local L, dm, rec = P.lib, job.copy.dm, job.rec
    if name == "positions" then
        G.pos, rec.positions = readList(P, get(L.Q, "GetAllVertexPositions"), "GeometryScriptVectorList",
            get(L.List, "ConvertVectorListToArray"), args(dm, "<list>", false, false))
    elseif name == "triangles" then
        G.tris, rec.triangles = readList(P, get(L.Q, "GetAllTriangleIndices"), "GeometryScriptTriangleList",
            get(L.List, "ConvertTriangleListToArray"), args(dm, "<list>", true, false))
    elseif name == "uvs" then
        G.uvs, rec.uvs = readList(P, get(L.UV, "GetMeshPerVertexUVs"), "GeometryScriptUVList",
            get(L.List, "ConvertUVListToArray"), args(dm, 0, "<list>", false, false, false))
    elseif name == "normals" then
        G.normals, rec.normals = readList(P, get(L.Nrm, "GetMeshPerVertexNormals"), "GeometryScriptVectorList",
            get(L.List, "ConvertVectorListToArray"), args(dm, "<list>", false, false, false))
    elseif name == "materials" then
        G.matids, rec.material_ids = readList(P, get(L.Mat, "GetAllTriangleMaterialIDs"), "GeometryScriptIndexList",
            get(L.List, "ConvertIndexListToArray"), args(dm, "<list>", false))
    elseif name == "weights" then
        local W = L.W
        local has = pack(pcall(get(W, "MeshHasBoneWeights"), dm, false, newStruct("GeometryScriptBoneWeightProfile")))
        local weights = { has = has[1] and describeReturns(has) or clip(has[2]), valid = 0, sample = {} }
        local getWeights = get(W, "GetVertexBoneWeights")
        for vid = 0, math.min(job.copy.verts or 0, K.WEIGHT_SAMPLE) - 1 do
            local results = pack(pcall(getWeights, dm, vid, {}, false, newStruct("GeometryScriptBoneWeightProfile")))
            if not results[1] then
                weights.error = clip(results[2])
                break
            end
            local list = pickArray(results, dm)
            if list ~= nil and count(list) > 0 then
                weights.valid = weights.valid + 1
                if #weights.sample < K.WEIGHT_DETAIL then
                    local bones = {}
                    for _, w in ipairs(listOf(list, 8)) do
                        bones[#bones + 1] = { bone = get(w, "BoneIndex"), weight = get(w, "Weight") }
                    end
                    weights.sample[#weights.sample + 1] = { vid = vid, bones = arr(bones) }
                end
            end
        end
        weights.sample = arr(weights.sample)
        rec.weights = weights
    end
end

local FETCH_ORDER = { "positions", "triangles", "uvs", "normals", "materials", "weights" }

local function slotName(job, id)
    local slots = job.comp.rec.slots or {}
    local name = slots[(id or 0) + 1]
    if name == nil or name == "" or name == "None" then
        name = "mat" .. tostring(id or 0)
    end
    return safeName(name)
end

-- Emits OBJ lines within the frame budget; returns true when the file is complete.
local function emitStep(P, G, job)
    local deadline = nowMs() + cfg.FrameBudgetMs
    local parts = G.parts
    local arrays = job.copy.kind == "arrays"
    while true do
        for _ = 1, K.ITEMS_PER_CHECK do
            local section, i = G.section, G.i
            local line = nil
            if section == "v" then
                if i >= G.nv then
                    G.section, G.i = (G.uvs and "vt") or (G.normals and "vn") or "f", 0
                else
                    local ok, x, y, z = pcall(readXYZ, item(G.pos, i))
                    if not ok or type(x) ~= "number" then
                        x, y, z = 0, 0, 0
                        G.badVerts = G.badVerts + 1
                    end
                    line = string.format("v %.4f %.4f %.4f", x, y, z)
                    G.i = i + 1
                end
            elseif section == "vt" then
                if i >= G.nv then
                    G.section, G.i = G.normals and "vn" or "f", 0
                else
                    local ok, u, v = pcall(readXY, item(G.uvs, i))
                    if not ok or type(u) ~= "number" then
                        u, v = 0, 0
                    end
                    line = string.format("vt %.5f %.5f", u, 1 - v)
                    G.i = i + 1
                end
            elseif section == "vn" then
                if i >= G.nv then
                    G.section, G.i = "f", 0
                else
                    local ok, x, y, z = pcall(readXYZ, item(G.normals, i))
                    if not ok or type(x) ~= "number" then
                        x, y, z = 0, 0, 1
                    end
                    line = string.format("vn %.4f %.4f %.4f", x, y, z)
                    G.i = i + 1
                end
            elseif section == "f" then
                if i >= G.nf then
                    return true
                end
                local a, b, c
                if arrays then
                    a, b, c = item(G.tris, i * 3), item(G.tris, i * 3 + 1), item(G.tris, i * 3 + 2)
                else
                    local tri = item(G.tris, i)
                    local ok
                    ok, a, b, c = pcall(readXYZ, tri)
                    if not ok then
                        a = nil
                    end
                end
                G.i = i + 1
                if type(a) == "number" and type(b) == "number" and type(c) == "number"
                    and a >= 0 and b >= 0 and c >= 0 and a < G.nv and b < G.nv and c < G.nv then
                    local id = G.matids and item(G.matids, i) or 0
                    if id ~= G.material then
                        G.material = id
                        local mtl = slotName(job, id)
                        G.used[mtl] = true
                        parts[#parts + 1] = "usemtl " .. mtl
                        G.bytes = G.bytes + #mtl + 8
                    end
                    a, b, c = a + 1, b + 1, c + 1
                    if G.uvs and G.normals then
                        line = string.format("f %d/%d/%d %d/%d/%d %d/%d/%d", a, a, a, b, b, b, c, c, c)
                    elseif G.uvs then
                        line = string.format("f %d/%d %d/%d %d/%d", a, a, b, b, c, c)
                    elseif G.normals then
                        line = string.format("f %d//%d %d//%d %d//%d", a, a, b, b, c, c)
                    else
                        line = string.format("f %d %d %d", a, b, c)
                    end
                    G.faces = G.faces + 1
                else
                    G.badFaces = G.badFaces + 1
                end
            end
            if line ~= nil then
                parts[#parts + 1] = line
                G.bytes = G.bytes + #line + 1
                if S.bytes + G.bytes > K.BYTES_MAX then
                    G.overflow = true
                    return true
                end
            end
        end
        if nowMs() >= deadline then
            return false
        end
    end
end

local function finishJob(P, R, G, job)
    local rec = job.rec
    if G.parts ~= nil and not G.overflow then
        local header = {
            "# AbsoluteRU TASK-050 model probe: " .. tostring(job.comp.name),
            "# asset " .. tostring(job.comp.rec.asset and job.comp.rec.asset.path),
            "# source " .. tostring(job.copy.method) .. "; Unreal units (cm), Z up, left-handed; vt = (u, 1 - v)",
            "o " .. safeName(job.comp.name),
        }
        local content = table.concat(header, "\n") .. "\n" .. table.concat(G.parts, "\n") .. "\n"
        local name = "meshes/" .. safeName(job.comp.name) .. ".obj"
        local path = writeText(name, content)
        S.bytes = S.bytes + #content
        local used = {}
        for mtl in pairs(G.used) do
            used[#used + 1] = mtl
        end
        table.sort(used)
        rec.obj = path and name or nil
        rec.obj_path = path
        rec.obj_verts, rec.obj_faces, rec.obj_bytes = G.nv, G.faces, #content
        rec.obj_uv, rec.obj_normals = G.uvs ~= nil, G.normals ~= nil
        rec.bad_verts, rec.bad_faces, rec.usemtl = G.badVerts, G.badFaces, arr(used)
        if not rec.obj_uv or not rec.obj_normals then
            rec.obj_note = "uv/normals unavailable: v/f only where missing"
        end
        if path ~= nil and R.obj == nil then
            R.obj = name
        end
    elseif G.overflow then
        rec.obj_note = "skipped: probe byte ceiling " .. tostring(K.BYTES_MAX)
    end
    G.parts, G.pos, G.tris, G.uvs, G.normals, G.matids = nil, nil, nil, nil, nil, nil
    if job.copy ~= nil then
        job.copy.dm = nil
    end
    G.ji, G.phase = G.ji + 1, "copy"
end

STAGES[#STAGES + 1] = { "geometry", function(P, R)
    if cfg.GeometryMeshes <= 0 then
        R.geometry = { skipped = "GeometryMeshes = 0" }
        return true
    end
    local G = P.geo
    if G == nil then
        G = { ji = 1, phase = "copy", jobs = {} }
        P.geo = G
        local list = {}
        for _, c in ipairs(P.comps or {}) do
            if c.asset ~= nil and c.kind ~= "groom" then
                list[#list + 1] = c
            end
        end
        table.sort(list, meshOrder)
        local meshes = {}
        for index = 1, math.min(cfg.GeometryMeshes, #list) do
            local c = list[index]
            local rec = { component = c.name, kind = c.kind, asset = c.rec.asset and c.rec.asset.path, tries = arr({}) }
            meshes[#meshes + 1] = rec
            G.jobs[#G.jobs + 1] = { comp = c, rec = rec, attempts = attemptsFor(P, c), ai = 1 }
        end
        R.geometry = { order = arr((function()
            local names = {}
            for _, c in ipairs(list) do
                names[#names + 1] = c.name
            end
            return names
        end)()), meshes = arr(meshes) }
        if not P.gs and P.lib.Proc == nil then
            R.geometry.note = "GeometryScript and KismetProceduralMeshLibrary unavailable"
            R.copy = "fail"
            for _, rec in ipairs(meshes) do
                rec.result = "skipped: no geometry API"
            end
            return false
        end
        return "again"
    end
    local job = G.jobs[G.ji]
    if job == nil then
        return R.obj ~= nil
    end
    local rec = job.rec
    if G.phase == "copy" then
        local label = job.attempts[job.ai]
        if label == nil then
            if job.copy == nil then
                rec.result = "fail"
                G.ji = G.ji + 1
                return "again"
            end
            -- The first successful attempt goes to the OBJ.
            rec.result, rec.used = "ok", job.copy.method
            local nv = job.copy.verts or 0
            if nv > K.VERTS_MAX then
                rec.obj_note = "skipped: " .. tostring(nv) .. " vertices > " .. tostring(K.VERTS_MAX)
                finishJob(P, R, G, job)
                return "again"
            end
            G.phase, G.fi = "fetch", 1
            return "again"
        end
        R.geometry.current = tostring(job.comp.name) .. " " .. label
        writeProbe()
        local ok, try = pcall(copyAttempt, P, job, label)
        if not ok then
            try = { method = label, result = "error: " .. clip(try) }
            noteError("geometry", try.result)
        end
        local view = {}
        for key, value in pairs(try) do
            if key ~= "dm" and key ~= "arrays" then
                view[key] = value
            end
        end
        rec.tries[#rec.tries + 1] = view
        R.geometry.current = nil
        if try.result == "ok" and job.copy == nil then
            job.copy = try
            R.copy = R.copy or (label .. ":" .. tostring(try.verts))
        end
        job.ai = job.ai + 1
        return "again"
    elseif G.phase == "fetch" then
        if job.copy.kind == "arrays" then
            local a = job.copy.arrays
            G.pos, G.tris, G.normals, G.uvs = a.pos, a.tris, a.normals, a.uvs
            if count(G.normals) == 0 then
                G.normals = nil
            end
            if count(G.uvs) == 0 then
                G.uvs = nil
            end
            rec.positions, rec.triangles = "arrays", "arrays"
            G.nf = math.floor(count(G.tris) / 3)
        else
            local name = FETCH_ORDER[G.fi]
            if name ~= nil then
                local ok, err = pcall(fetchStep, P, G, job, name)
                if not ok then
                    rec[name .. "_error"] = clip(err)
                end
                G.fi = G.fi + 1
                return "again"
            end
            if count(G.uvs) == 0 then
                G.uvs = nil
            end
            if count(G.normals) == 0 then
                G.normals = nil
            end
            if count(G.matids) == 0 then
                G.matids = nil
            end
            G.nf = G.tris ~= nil and count(G.tris) or 0
        end
        G.nv = job.copy.verts or count(G.pos)
        if G.pos ~= nil then
            G.nv = math.min(G.nv, count(G.pos))
        end
        if G.uvs ~= nil and count(G.uvs) < G.nv then
            G.uvs = nil
        end
        if G.normals ~= nil and count(G.normals) < G.nv then
            G.normals = nil
        end
        if (G.pos == nil or G.tris == nil) then
            rec.obj_note = "positions or triangles unavailable"
            finishJob(P, R, G, job)
            G.parts = nil
            return "again"
        end
        G.parts, G.section, G.i, G.bytes, G.faces = {}, "v", 0, 0, 0
        G.badVerts, G.badFaces, G.used, G.material, G.overflow = 0, 0, {}, nil, false
        G.phase = "emit"
        return "again"
    elseif G.phase == "emit" then
        if emitStep(P, G, job) then
            finishJob(P, R, G, job)
        end
        return "again"
    end
    return false
end }

-- Textures (TASK-051) -------------------------------------------------------------
-- Every effective texture parameter of every material slot -> one PNG per unique
-- texture (Canvas BLEND_Opaque into a render target of the texture's size and
-- colour space, then ExportRenderTarget), textures.json and materials_index.json.
-- Inserted before "geometry" by Start when ModelExport.Textures = true.

local function isNormalTexture(rec)
    local name = tostring(rec.name or ""):lower()
    local compression = tostring(rec.CompressionSettings or "")
    return compression == "1" or compression:find("Normal", 1, true) ~= nil
        or name:find("_n$") ~= nil or name:find("_nrm", 1, true) ~= nil or name:find("normal", 1, true) ~= nil
end

local function noteTexture(T, texture, use)
    local path = objectPath(texture)
    if path == nil then
        return nil
    end
    local rec = T.byPath[path]
    if rec == nil then
        rec = { path = path, name = objectName(texture) or U.shortName(path), class = className(texture), uses = {}, refs = {} }
        T.byPath[path] = rec
        T.list[#T.list + 1] = rec
        T.objects[path] = texture
    end
    rec.uses[#rec.uses + 1] = use
    local ref = { path = path, name = rec.name }
    rec.refs[#rec.refs + 1] = ref
    return ref
end

-- Effective value of a parameter on the slot's top material: K2_Get*ParameterValue
-- (MaterialInstanceDynamic), else the first value found down the chain.
local function effective(top, method, name, fallback, via)
    local ok, value = callMethod(top, method, name)
    if ok and value ~= nil then
        via.K2 = via.K2 + 1
        return value
    end
    via.chain = via.chain + 1
    return fallback
end

local function slotIndex(T, c, m)
    local top = m.material
    local slot = { index = m.index, slot = m.slot, material = objectName(top), chain = {}, scalar = {}, vector = {}, textures = {} }
    local order = { scalar = {}, vector = {}, texture = {} }
    local first = { scalar = {}, vector = {}, texture = {} }
    local kinds = { ScalarParameterValues = "scalar", VectorParameterValues = "vector", TextureParameterValues = "texture" }
    local current, depth = top, 0
    while current ~= nil and objectPath(current) ~= nil and depth < K.CHAIN_MAX do
        depth = depth + 1
        slot.chain[#slot.chain + 1] = { name = objectName(current), class = className(current) }
        materialParams(current, function(field, name, value)
            local kind = kinds[field]
            if kind ~= nil and first[kind][name] == nil then
                first[kind][name] = value == nil and false or value
                order[kind][#order[kind] + 1] = name
            end
        end)
        current = get(current, "Parent")
    end
    slot.chain = arr(slot.chain)
    local via = { K2 = 0, chain = 0 }
    for _, name in ipairs(order.scalar) do
        local value = effective(top, "K2_GetScalarParameterValue", name, first.scalar[name], via)
        slot.scalar[name] = type(value) == "number" and value or describe(value)
    end
    for _, name in ipairs(order.vector) do
        slot.vector[name] = describe(effective(top, "K2_GetVectorParameterValue", name, first.vector[name], via))
    end
    for _, name in ipairs(order.texture) do
        local texture = effective(top, "K2_GetTextureParameterValue", name, first.texture[name], via)
        if texture ~= nil and texture ~= false then
            slot.textures[name] = noteTexture(T, texture, {
                component = c.name, slot_index = m.index, slot_name = m.slot, material = slot.material, param = name,
            }) or describe(texture)
        end
    end
    slot.values_via = via
    return slot
end

-- Fields a costume's shared texture takes from the capture that exported it (TASK-052).
K.TEX_SHARED_FIELDS = { "file", "file_linear", "w", "h", "status", "error", "flat", "streamed", "srgb", "rt_format",
    "normal_avg", "pixels", "exists" }

local function texRefresh(T)
    for _, rec in ipairs(T.list) do
        if rec.source ~= nil then
            for _, key in ipairs(K.TEX_SHARED_FIELDS) do
                rec[key] = rec.source[key]
            end
        end
    end
end

local function texturesJson(T)
    texRefresh(T)
    for _, rec in ipairs(T.list) do
        for _, ref in ipairs(rec.refs) do
            ref.file, ref.file_linear = rec.file, rec.file_linear
        end
    end
    local list = {}
    for _, rec in ipairs(T.list) do
        local view = {}
        for key, value in pairs(rec) do
            if key ~= "refs" and key ~= "source" then
                view[key] = value
            end
        end
        list[#list + 1] = view
    end
    writeJson(T.jsonDir .. "textures.json", { actor = T.actor, summary = T.summary, textures = arr(list) })
    writeJson(T.jsonDir .. "materials_index.json", { actor = T.actor, components = arr(T.index) })
end

-- Render job on a world context object, or nil and the reason.
local function texJob(ctx)
    local lib = importSafe("KismetRenderingLibrary")
    for _, name in ipairs({ "CreateRenderTarget2D", "BeginDrawCanvasToRenderTarget", "EndDrawCanvasToRenderTarget",
        "ExportRenderTarget", "ReadRenderTargetPixel" }) do
        if type(get(lib, name)) ~= "function" then
            return nil, "KismetRenderingLibrary." .. name .. " unavailable"
        end
    end
    local formats, blend = importSafe("ETextureRenderTargetFormat"), importSafe("EBlendMode")
    local J = {
        lib = lib, ctx = ctx, targets = {}, formatSrgb = get(formats, "RTF_RGBA8_SRGB") or 3,
        formatLinear = get(formats, "RTF_RGBA8") or 2, blendOpaque = get(blend, "BLEND_Opaque") or 0,
    }
    J.format = J.formatSrgb
    return J
end

-- Texture state of one export: jsonDir prefixes textures.json / materials_index.json.
-- The wardrobe replaces total, share, fileNames and known with session-wide tables.
local function texState(J, actor, jsonDir)
    local T = {
        job = J, list = {}, byPath = {}, objects = {}, index = {}, queue = {}, qi = 1, fileNames = {},
        files = 0, bytes = 0, actor = actor, jsonDir = jsonDir or "", texDir = "textures/",
        maxFiles = K.TEX_FILES_MAX, maxMB = K.TEX_MB_MAX,
    }
    T.share, T.total = T, T
    return T
end

-- Forced mips and one queue item per colour space.
local function texQueue(T, rec, due)
    local J = T.job
    local texture = T.objects[rec.path]
    local srgb = U.prepareMips(texture, rec)
    rec.status = "pending"
    local variants
    if srgb == true then
        variants = { { "file", ".png", J.formatSrgb, "RTF_RGBA8_SRGB" } }
    elseif srgb == false then
        variants = { { "file", ".png", J.formatLinear, "RTF_RGBA8" } }
    else
        variants = { { "file", ".srgb.png", J.formatSrgb, "RTF_RGBA8_SRGB" },
            { "file_linear", ".linear.png", J.formatLinear, "RTF_RGBA8" } }
    end
    rec.rt_format = srgb == nil and "both" or variants[1][4]
    for _, variant in ipairs(variants) do
        local base = T.texDir .. safeName(rec.name)
        local file, n = base .. variant[2], 1
        while T.fileNames[file] do
            n = n + 1
            file = base .. "_" .. n .. variant[2]
        end
        T.fileNames[file] = true
        rec[variant[1]] = file
        T.queue[#T.queue + 1] = { rec = rec, object = texture, field = variant[1], file = file, format = variant[3], due = due }
    end
end

-- Classes Canvas cannot draw into a 2D target (TASK-053): skipped before any RT.
K.TEX_SKIP_CLASSES = { Texture2DArray = true, TextureCube = true, TextureCubeArray = true, VolumeTexture = true }

local function texSkipClass(rec)
    local class = tostring(rec.class or "")
    return K.TEX_SKIP_CLASSES[class] == true or class:find("^TextureRenderTarget") ~= nil
end

-- Collection and the export queue. A texture in T.known (exported earlier this
-- session) is not queued: rec.source points at the record that exported it.
local function texCollect(T, comps)
    for _, c in ipairs(comps or {}) do
        local comp = { component = c.name, mesh = c.rec.asset and c.rec.asset.name, slots = {} }
        for _, m in ipairs(c.mats or {}) do
            local ok, slot = pcall(slotIndex, T, c, m)
            if ok then
                comp.slots[#comp.slots + 1] = slot
            else
                noteError("textures", slot)
            end
        end
        comp.slots = arr(comp.slots)
        T.index[#T.index + 1] = comp
    end
    local due = nowMs() + cfg.MipWaitMs
    T.new, T.shared = 0, 0
    for _, rec in ipairs(T.list) do
        rec.uses = arr(rec.uses)
        local known = T.known and T.known[rec.path] or nil
        if known ~= nil then
            T.shared = T.shared + 1
            rec.source, rec.shared = known, true
        else
            T.new = T.new + 1
            if T.known ~= nil then
                T.known[rec.path] = rec
            end
            if texSkipClass(rec) then
                rec.status, rec.reason = "skipped", tostring(rec.class)
            elseif T.noExport then
                rec.status = "not exported"
            else
                texQueue(T, rec, due)
            end
        end
    end
end

local function texSetup(P, R)
    local out = {}
    R.textures = out
    local ctx, ctxVia = P.actor, "actor"
    if ctx == nil and type(GetContextObject) == "function" then
        local ok, value = pcall(GetContextObject)
        ctx, ctxVia = ok and value or nil, "GetContextObject"
    end
    local J, err = texJob(ctx)
    if J == nil then
        out.error = err
        return false
    end
    out.context = ctxVia .. " " .. tostring(objectName(ctx))
    local T = texState(J, R.actor_class)
    P.tex = T
    texCollect(T, P.comps)
    out.unique, out.queued, out.json, out.index = #T.list, #T.queue, "textures.json", "materials_index.json"
    texturesJson(T)
    return true
end

-- The first export checks that ExportRenderTarget created the folder; if not,
-- files are named "textures+x.png" (ModelExport.ps1 restores the folder).
local function texExport(T, rt, file)
    local share = T.share
    local function run()
        local name = share.flatNames and (file:gsub("/", "+")) or file
        local result = U.exportTarget(T.job, rt, S.dir, S.prefix .. name, fileExists)
        result.name = name
        return result
    end
    local result = run()
    if not share.folderChecked and result.call == "ok" and result.exists ~= nil then
        share.folderChecked = true
        if result.exists == false then
            share.flatNames = true
            result = run()
        end
    end
    return result
end

local function pixelView(px)
    local view = { read = px.read, distinct = px.distinct, samples = {} }
    local sum, n = { 0, 0, 0 }, 0
    for _, s in ipairs(px.samples) do
        if s.r ~= nil then
            view.samples[#view.samples + 1] = { s.r, s.g, s.b, s.a }
            sum[1], sum[2], sum[3], n = sum[1] + s.r, sum[2] + (s.g or 0), sum[3] + (s.b or 0), n + 1
        end
    end
    view.samples = arr(view.samples)
    return view, n > 0 and arr({ math.floor(sum[1] / n + 0.5), math.floor(sum[2] / n + 0.5), math.floor(sum[3] / n + 0.5) }) or nil
end

local function texExportOne(T, entry)
    local rec, texture = entry.rec, entry.object
    local function fail(err)
        rec.status = "fail"
        rec.error = (rec.error and rec.error .. "; " or "") .. entry.field .. ": " .. clip(err)
    end
    -- A wardrobe capture finishing after the costume changed: the texture may be gone.
    if objectPath(texture) == nil then
        rec.status = "stale"
        return
    end
    local w, h = textureSize(texture)
    rec.w, rec.h = w, h
    if w == nil then
        return fail("no size")
    end
    local bytes = w * h * 4
    local total = T.total
    if total.files + 1 > T.maxFiles or (total.bytes + bytes) / 1048576 > T.maxMB then
        T.limited = true
        if rec.status == "pending" then
            rec.status = "skipped: limit"
        end
        warn("[AbsruModel] limit files=" .. total.files .. " mb=" .. U.mb(total.bytes) .. " max_files=" .. T.maxFiles
            .. " max_mb=" .. T.maxMB)
        return
    end
    if rec.streamed == nil then
        local okStream, streamed = callMethod(texture, "IsFullyStreamedIn")
        if okStream then
            rec.streamed = streamed == true
        else
            rec.streamed = "unknown"
        end
    end
    local J = T.job
    local rt, how = U.createTarget(J, w, h, entry.format)
    if rt == nil then
        return fail("create: " .. tostring(how))
    end
    U.clearTarget(J, rt)
    local ok, err = U.canvasCopy(J, texture, rt, w, h)
    if not ok then
        U.releaseTarget(J, rt)
        return fail(err)
    end
    local result = texExport(T, rt, entry.file)
    if entry.field == "file" then
        local px = U.readPixels(J, rt, w, h, K.TEX_GRID)
        local avg
        rec.pixels, avg = pixelView(px)
        if not px.read then
            rec.flat = "unknown"
        else
            rec.flat = px.distinct == 1 and math.max(w, h) > K.TEX_FLAT_SIDE
        end
        if isNormalTexture(rec) then
            rec.normal_avg = avg
        end
    end
    U.releaseTarget(J, rt)
    if result.call ~= "ok" then
        return fail("export: " .. tostring(result.call))
    end
    T.files, T.bytes = T.files + 1, T.bytes + bytes
    if total ~= T then
        total.files, total.bytes = total.files + 1, total.bytes + bytes
    end
    rec[entry.field] = result.name
    rec.exists = result.exists
    if rec.status ~= "fail" then
        rec.status = "ok"
    end
end

-- Releases the render targets, counts the records, rewrites the JSON files.
local function texSummary(T)
    for index = T.qi, #T.queue do
        local rec = T.queue[index].rec
        if rec.status == "pending" then
            rec.status = "skipped: limit"
        end
    end
    if T.job ~= nil then
        for _, rt in ipairs(T.job.targets) do
            pcall(T.job.lib.ReleaseRenderTarget2D, rt)
        end
        T.job.targets = {}
    end
    texRefresh(T)
    local sum = { done = 0, failed = 0, flat = 0, streamed_unknown = 0, skipped = 0, unsupported = 0 }
    for _, rec in ipairs(T.list) do
        if rec.status == "ok" then
            sum.done = sum.done + 1
        elseif rec.status == "fail" then
            sum.failed = sum.failed + 1
        elseif rec.status == "skipped" then
            sum.unsupported = sum.unsupported + 1
        else
            sum.skipped = sum.skipped + 1
        end
        if rec.flat == true then
            sum.flat = sum.flat + 1
        end
        if rec.streamed ~= nil and rec.streamed ~= true then
            sum.streamed_unknown = sum.streamed_unknown + 1
        end
    end
    sum.files, sum.mb, sum.limited, sum.flat_names = T.files, U.mb(T.bytes), T.limited == true, T.share.flatNames == true
    T.summary = sum
    texturesJson(T)
    return sum
end

local function texFinish(P, R, T)
    local sum = texSummary(T)
    for key, value in pairs(sum) do
        R.textures[key] = value
    end
    R.textures.current = nil
    warn("[AbsruModel] textures done=" .. sum.done .. " failed=" .. sum.failed .. " skipped=" .. sum.unsupported
        .. " flat=" .. sum.flat
        .. " streamed_unknown=" .. sum.streamed_unknown .. " mb=" .. tostring(sum.mb)
        .. " json=" .. tostring(S.dir) .. tostring(S.prefix) .. "textures.json")
    return sum.done > 0 or #T.list == 0
end

-- One queue item: "done" (queue empty or limit), "wait" (mips) or "again".
-- before(entry) runs just before the export (the probe file shows a crash site).
local function texStep(T, stage, before)
    local entry = not T.limited and T.queue[T.qi] or nil
    if entry == nil then
        return "done"
    end
    if entry.due > nowMs() then
        return "wait"
    end
    T.qi = T.qi + 1
    if before ~= nil then
        before(entry)
    end
    local ok, err = pcall(texExportOne, T, entry)
    if not ok then
        entry.rec.status, entry.rec.error = "fail", clip(err)
        noteError(stage, err)
    end
    if T.qi % K.TEX_SAVE_EVERY == 0 then
        texturesJson(T)
    end
    return "again"
end

local TEXTURES_STAGE = { "textures", function(P, R)
    local T = P.tex
    if T == nil then
        return texSetup(P, R) and "again" or false
    end
    local state = texStep(T, "textures", function(entry)
        R.textures.current = entry.file
        R.textures.exported = T.files
        writeProbe()
    end)
    if state == "done" then
        return texFinish(P, R, T)
    end
    return "again"
end }

STAGES[#STAGES + 1] = { "done", function()
    return true
end }

-- Wardrobe (TASK-052) --------------------------------------------------------------
-- ModelExport.Wardrobe = true replaces the one-shot probe. While a WardrobePanels
-- panel is open, a scan every ScanSec finds actors with a skeletal mesh under
-- /Game/Arts/Character/, signs each costume (mesh paths + top MI paths, a MID counts
-- as its parent) and captures every signature that stays StableSec on the active
-- actor: components + material/texture collection at once (object references are
-- kept), PNG exports one by one afterwards. Output in wardrobe/: scan.json (first
-- scan), <costume>/{components,materials_index,textures}.json, textures/*.png (once
-- per session), skeleton.json (once), index.json (after every capture).

-- TASK-053: only the panel root opens the wardrobe, Close/Destroy of that root closes
-- it (OnPanelClose), the active actor is the PreviewClasses slot (never NPC), and
-- scans.jsonl records every slot / signature change.

K.WARD_DIR = "wardrobe/"
K.WARD_CLASSES = { "Character", "SkeletalMeshActor", "Pawn" }
K.WARD_ASSET_ROOT = "/Game/Arts/Character/"
K.WARD_ACTORS_MAX = 400       -- actors examined per scan
K.WARD_CANDIDATES_MAX = 32
K.WARD_RENDER_SEC = 0.2       -- WasRecentlyRendered tolerance
K.WARD_OPEN_MAX_SEC = 3600    -- no working close check: stop scanning after an hour
K.WARD_RECHECK_SCANS = 10     -- an actor without a character mesh is signed again after this many scans
K.WARD_CLOSE_POLLS = 3        -- TASK-053: fallback close needs this many "closed" polls in a row
K.WARD_NO_PREVIEW_SEC = 10    -- "wardrobe no preview actor" after this long without one
K.WARD_NEAR_CM = 2000         -- classes listed in that line: camera_dist up to this
K.WARD_ROOTLESS_OPENS = 5     -- "wardrobe no root" after this many child opens without a root
K.SKEL_ASSET_FIELDS = { "SkeletalMesh", "SkinnedAsset", "SkeletalMeshAsset" }
K.SKEL_ASSET_METHODS = { "GetSkeletalMeshAsset", "GetSkinnedAsset" }

local function componentUid(component)
    local uid = nil
    pcall(function() uid = component.uid or component.UID or component.__cname end)
    return tostring(uid or "?")
end

local function componentsOf(actor, className)
    local lib = importSafe(className)
    if lib == nil then
        return {}
    end
    local results = pack(pcall(function() return actor:K2_GetComponentsByClass(lib) end))
    return listOf(results[1] and pickArray(results) or nil, K.COMPONENTS_MAX)
end

local function topMaterialPath(material)
    if tostring(className(material) or ""):find("Dynamic", 1, true) then
        local parent = get(material, "Parent")
        if objectPath(parent) ~= nil then
            return objectPath(parent)
        end
    end
    return objectPath(material) or "-"
end

-- Costume signature of an actor: sorted "mesh|MI,MI" of visible mesh components.
-- Returns signature, part count, leader component (character skeletal mesh without
-- a leader pose, most slots) and whether a /Game/Arts/Character/ skeletal mesh exists.
local function wardSign(actor)
    local parts, leader, best, character = {}, nil, -1, false
    for _, class in ipairs({ "SkeletalMeshComponent", "StaticMeshComponent" }) do
        for _, component in ipairs(componentsOf(actor, class)) do
            local okVisible, visible = callMethod(component, "IsVisible")
            local asset
            if class == "SkeletalMeshComponent" then
                asset = firstValue(component, K.SKEL_ASSET_FIELDS, K.SKEL_ASSET_METHODS)
            else
                asset = firstValue(component, { "StaticMesh" }, { "GetStaticMesh" })
            end
            local path = objectPath(asset)
            if path ~= nil and not (okVisible and visible == false) then
                local okNum, num = callMethod(component, "GetNumMaterials")
                num = okNum and tonumber(num) or 0
                local mats = {}
                for index = 0, math.min(num, 64) - 1 do
                    local okMat, material = callMethod(component, "GetMaterial", index)
                    mats[#mats + 1] = okMat and topMaterialPath(material) or "-"
                end
                parts[#parts + 1] = path .. "|" .. table.concat(mats, ",")
                if class == "SkeletalMeshComponent" and path:sub(1, #K.WARD_ASSET_ROOT) == K.WARD_ASSET_ROOT then
                    character = true
                    local led = weakName(get(component, "LeaderPoseComponent")) or weakName(get(component, "MasterPoseComponent"))
                    if led == nil and num > best then
                        leader, best = component, num
                    end
                end
            end
        end
    end
    table.sort(parts)
    return table.concat(parts, ";"), #parts, leader, character
end

local function actorsOfClass(W, statics, name, tried, consider)
    local class = importSafe(name)
    if class == nil then
        tried[#tried + 1] = name .. ": no class"
        return
    end
    local array, err = nil, nil
    for _, extra in ipairs({ {}, { {} } }) do
        local results = pack(pcall(statics.GetAllActorsOfClass, W.ctx, class, unpack(extra)))
        if results[1] then
            array = pickArray(results)
            if array ~= nil then
                break
            end
        else
            err = results[2]
        end
    end
    tried[#tried + 1] = name .. ": " .. (array ~= nil and tostring(count(array)) or clip(err or "no array"))
    for _, actor in ipairs(listOf(array, K.WARD_ACTORS_MAX)) do
        consider(actor, "GetAllActorsOfClass(" .. name .. ")")
    end
end

-- Candidates: the player character, then GetAllActorsOfClass. "Actor" only on the
-- first scan and only when nothing but the player was found.
local function wardCandidates(W, first)
    local statics = importSafe("GameplayStatics")
    local list, seen, tried, examined = {}, {}, {}, 0
    local t0 = nowMs()
    local function consider(actor, via)
        if actor == nil then
            return
        end
        local path = objectPath(actor)
        if path == nil or seen[path] then
            return
        end
        seen[path] = true
        -- TASK-053: preview-class actors and the player are signed every scan and never
        -- wait for the budget or the caps. Other actors (NPC, other players) are only
        -- listed for scan.json / scans.jsonl: signed once, re-signed every WARD_RECHECK_SCANS scans.
        local class = className(actor)
        local preview = cfg.PreviewSet[tostring(class)] == true
        local st = W.actors[path]
        if not preview and path ~= W.player then
            if #list >= K.WARD_CANDIDATES_MAX or examined >= K.WARD_ACTORS_MAX then
                return
            end
            if st ~= nil and st.cand ~= nil and W.scans - st.signed < K.WARD_RECHECK_SCANS then
                st.cand.actor = actor
                list[#list + 1] = st.cand
                return
            end
            local rejected = W.rejected[path]
            if rejected ~= nil and W.scans - rejected < K.WARD_RECHECK_SCANS then
                return
            end
            if not first and nowMs() - t0 > cfg.FrameBudgetMs then
                W.budgetSkips = (W.budgetSkips or 0) + 1
                return
            end
        end
        examined = examined + 1
        local sig, parts, leader, character = wardSign(actor)
        if character then
            local c = { actor = actor, path = path, class = class, via = via, sig = sig, parts = parts, leader = leader,
                preview = preview }
            list[#list + 1] = c
            if st == nil then
                st = {}
                W.actors[path] = st
            end
            st.cand, st.signed = c, W.scans
        else
            W.rejected[path] = W.scans
        end
    end
    local okPlayer, player = pcall(function() return statics.GetPlayerCharacter(W.ctx, 0) end)
    player = okPlayer and player or nil
    W.player = objectPath(player)
    consider(player, "GetPlayerCharacter")
    for _, name in ipairs(K.WARD_CLASSES) do
        actorsOfClass(W, statics, name, tried, consider)
    end
    local others = 0
    for _, c in ipairs(list) do
        if c.path ~= W.player then
            others = others + 1
        end
    end
    if first and others == 0 then
        local t0 = nowMs()
        actorsOfClass(W, statics, "Actor", tried, consider)
        W.actorScanMs = nowMs() - t0
    end
    return list, tried, examined
end

local function cameraLocation(W)
    local statics = importSafe("GameplayStatics")
    local ok, location = pcall(function()
        return statics.GetPlayerCameraManager(W.ctx, 0):GetCameraLocation()
    end)
    return ok and vec3(location) or nil
end

local function wardDetails(W, c)
    local okLevel, level = callMethod(c.actor, "GetLevel")
    c.level = okLevel and objectPath(level) or c.path:match("^(.-%.PersistentLevel)")
    local okLoc, location = callMethod(c.actor, "K2_GetActorLocation")
    c.location = okLoc and vec3(location) or nil
    if c.location ~= nil and W.camera ~= nil then
        local a, b = c.location, W.camera
        c.camera_dist = math.floor(math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) + 0.5)
    end
    local okR, rendered = callMethod(c.leader, "WasRecentlyRendered", K.WARD_RENDER_SEC)
    if not okR or type(rendered) ~= "boolean" then
        okR, rendered = callMethod(c.actor, "WasRecentlyRendered", K.WARD_RENDER_SEC)
    end
    if okR and type(rendered) == "boolean" then
        c.rendered = rendered
    else
        c.rendered = "unknown"
    end
    c.player = c.path == W.player
end

-- The preview slot (TASK-053): a PreviewClasses actor, the recently rendered one
-- nearest to the camera if there are several. The player's own character only while
-- no preview actor was seen since the root opened. NPC and other players never.
local function wardChoose(W, list)
    local best, previews = nil, 0
    local function rank(c)
        return (c.rendered == true and 0 or (c.rendered == "unknown" and 1 or 2)), c.camera_dist or math.huge
    end
    for _, c in ipairs(list) do
        if c.preview then
            previews = previews + 1
            if best == nil then
                best = c
            else
                local r1, d1 = rank(c)
                local r2, d2 = rank(best)
                if r1 < r2 or (r1 == r2 and d1 < d2) then
                    best = c
                end
            end
        end
    end
    if best ~= nil then
        W.previewSeen = true
        return best, previews == 1 and "preview class" or "preview class, rendered, nearest to camera"
    end
    if not W.previewSeen then
        for _, c in ipairs(list) do
            if c.player then
                return c, "player (no preview actor)"
            end
        end
    end
    return nil, W.previewSeen and "preview actor gone" or "no preview actor"
end

-- Up to n candidates nearest to the camera, for scans.jsonl.
local function nearestViews(list, n)
    local sorted = {}
    for _, c in ipairs(list) do
        sorted[#sorted + 1] = c
    end
    table.sort(sorted, function(a, b) return (a.camera_dist or math.huge) < (b.camera_dist or math.huge) end)
    local out = {}
    for index = 1, math.min(n, #sorted) do
        local c = sorted[index]
        out[#out + 1] = { class = c.class, dist = c.camera_dist, rendered = c.rendered, preview = c.preview == true,
            player = c.player }
    end
    return arr(out)
end

local function wardIndex(W)
    local views = {}
    for _, costume in ipairs(W.costumes) do
        local view = {}
        for key, value in pairs(costume) do
            if key ~= "T" and key ~= "startedMs" then
                view[key] = value
            end
        end
        views[#views + 1] = view
    end
    writeJson(K.WARD_DIR .. "index.json", {
        started = W.started, panels = W.panels, opens = W.opens, open = W.open, scans = W.scans,
        child_opens = W.childOpens, child_opens_closed = W.childOpensClosed, preview_classes = arr(cfg.PreviewClasses),
        preview_path_changes = W.pathChanges, signature_changes = W.sigChanges,
        open_check = W.openCheck, close_reason = W.closeReason, player = W.player, active = W.active,
        skeleton = W.skeleton, scan_ms = W.scanMs, budget_skips = W.budgetSkips,
        totals = { files = W.total.files, mb = U.mb(W.total.bytes), limited = W.limited == true,
            max_files = cfg.MaxFiles, max_mb = cfg.MaxMB, flat_names = W.share.flatNames == true },
        costumes = arr(views),
    })
end

local function wardFinish(W, costume)
    local T = costume.T
    if T ~= nil then
        local sum = texSummary(T)
        costume.textures, costume.textures_done, costume.textures_failed = #T.list, sum.done, sum.failed
        costume.textures_flat, costume.files, costume.mb = sum.flat, sum.files, sum.mb
        costume.textures_skipped = sum.unsupported
        local stale = 0
        for _, rec in ipairs(T.list) do
            if rec.status == "stale" then
                stale = stale + 1
            end
        end
        costume.stale = stale
        W.limited = W.limited or T.limited
    end
    costume.status = "done"
    costume.ms = math.floor(nowMs() - costume.startedMs + 0.5)
    warn("[AbsruModel] costume #" .. costume.n .. " name=" .. costume.name .. " comps=" .. costume.comps
        .. " textures new=" .. tostring(costume.textures_new or 0) .. " shared=" .. tostring(costume.textures_shared or 0)
        .. " skipped=" .. tostring(costume.textures_skipped or 0) .. " ms=" .. costume.ms)
    wardIndex(W)
end

local function wardMaybeClose(W)
    if not W.closing or W.exporting then
        return
    end
    W.closing = false
    warn("[AbsruModel] wardrobe close costumes=" .. #W.costumes .. " textures=" .. W.total.files
        .. " mb=" .. tostring(U.mb(W.total.bytes)) .. " reason=" .. tostring(W.closeReason))
    wardIndex(W)
end

local wardStep

-- PNG exports of the queued captures, one texture per step, one capture at a time.
wardStep = function()
    local W = S.W
    local costume = W.queue[1]
    if costume == nil or S.disabled then
        W.exporting = false
        wardMaybeClose(W)
        return
    end
    local T = costume.T
    local state = "done"
    if T ~= nil and not T.noExport then
        costume.status = "exporting"
        state = texStep(T, "wardrobe_textures")
    end
    if state == "done" then
        local ok, err = pcall(wardFinish, W, costume)
        if not ok then
            costume.status = "error: " .. clip(err)
            noteError("wardrobe_finish", err)
        end
        table.remove(W.queue, 1)
        if W.queue[1] == nil then
            W.exporting = false
            wardMaybeClose(W)
            return
        end
    end
    if not schedule(K.STEP_SEC, wardStep) then
        W.exporting = false
    end
end

local function wardKick(W)
    if W.exporting or W.queue[1] == nil then
        return
    end
    W.exporting = schedule(K.STEP_SEC, wardStep)
end

-- Components, skeleton (once), material index and texture queue of the active actor now.
local function wardCapture(W, c, reason)
    local t0 = nowMs()
    W.bySig[c.sig] = true
    local queries = {}
    local comps, records = gatherComponents({ c.actor }, queries, false)
    local leader = nil
    for _, comp in ipairs(comps) do
        if comp.kind == "skeletal" and comp.rec.leader == nil
            and (leader == nil or (comp.rec.material_count or 0) > (leader.rec.material_count or 0)) then
            leader = comp
        end
    end
    local base = safeName(leader and (leader.rec.asset and leader.rec.asset.name or leader.name) or c.class or "costume")
    local name, n = base, 1
    while W.names[name] do
        n = n + 1
        name = base .. "_" .. n
    end
    W.names[name] = true
    local dir = K.WARD_DIR .. name .. "/"
    local costume = {
        n = #W.costumes + 1, name = name, signature = c.sig, actor = c.class, actor_path = c.path,
        player = c.player, reason = reason, t = stamp("%Y-%m-%d %H:%M:%S"), status = "queued", comps = #comps,
        leader = leader and leader.name or nil, dir = dir, startedMs = t0,
        bones = leader and leader.rec.bones or nil,
        skeleton = leader and leader.rec.asset and leader.rec.asset.skeleton or nil,
    }
    W.costumes[#W.costumes + 1] = costume
    if W.skeleton == nil then
        local okS, sLeader, num, skeleton = pcall(writeSkeleton, comps, K.WARD_DIR .. "skeleton.json")
        if okS and sLeader ~= nil then
            W.skeleton = { leader = sLeader.name, bones = num, skeleton = skeleton, costume = name }
        elseif not okS then
            noteError("wardrobe_skeleton", sLeader)
        end
    end
    writeJson(dir .. "components.json", {
        actor = c.class, actor_path = c.path, costume = name, signature = c.sig, leader = costume.leader,
        bones = costume.bones, skeleton = costume.skeleton, queries = arr(queries), components = arr(records),
    })
    local J, err = nil, "Textures = false"
    if cfg.Textures then
        J, err = texJob(c.actor)
    end
    local T = texState(J, c.class, dir)
    T.texDir, T.maxFiles, T.maxMB = K.WARD_DIR .. "textures/", cfg.MaxFiles, cfg.MaxMB
    T.total, T.share, T.fileNames, T.known = W.total, W.share, W.fileNames, W.known
    if J == nil then
        T.noExport, costume.textures_note = true, err
        T.known = nil
    end
    texCollect(T, comps)
    texturesJson(T)
    costume.T = T
    costume.textures, costume.textures_new, costume.textures_shared = #T.list, T.new, T.shared
    costume.collect_ms = math.floor(nowMs() - t0 + 0.5)
    W.queue[#W.queue + 1] = costume
    wardIndex(W)
    wardKick(W)
end

local function candidateView(W, c)
    return {
        class = c.class, path = c.path, via = c.via, level = c.level, camera_dist = c.camera_dist,
        rendered = c.rendered, player = c.player, preview = c.preview == true, parts = c.parts,
        leader = objectName(c.leader), signature = c.sig, location = c.location,
    }
end

-- wardrobe/scans.jsonl: one line per costume change of the slot (kept in memory, rewritten).
K.WARD_SCANLOG_MAX = 500

local function wardScanLog(W, list, active, via, pathChanged)
    local line = {
        t = stamp("%H:%M:%S"), scan = W.scans, open = W.opens, class = active and active.class or nil,
        path = active and active.path or nil, path_changed = pathChanged, via = via,
        signature = active and clip(active.sig) or nil, parts = active and active.parts or nil,
        nearest = nearestViews(list, 5),
    }
    local ok, text = pcall(S.encode, line)
    if not ok or type(text) ~= "string" then
        return
    end
    W.scanLog[#W.scanLog + 1] = text
    if #W.scanLog > K.WARD_SCANLOG_MAX then
        table.remove(W.scanLog, 1)
    end
    writeText(K.WARD_DIR .. "scans.jsonl", table.concat(W.scanLog, "\n") .. "\n")
end

-- One scan: candidates, the preview slot and its signature timer. The slot keeps
-- its state when the preview actor is recreated with a new path (TASK-053): only a
-- new signature restarts StableSec. Captures come from the slot only.
local function wardScan(W, first)
    local t0 = nowMs()
    W.scans = W.scans + 1
    local list, tried, examined = wardCandidates(W, first)
    W.camera = cameraLocation(W)
    local now = nowMs()
    for _, c in ipairs(list) do
        wardDetails(W, c)
    end
    local active, via = wardChoose(W, list)
    W.scanMs = math.floor(nowMs() - t0 + 0.5)
    if first and W.opens == 1 then
        local views = {}
        for _, c in ipairs(list) do
            views[#views + 1] = candidateView(W, c)
        end
        writeJson(K.WARD_DIR .. "scan.json", {
            t = stamp("%Y-%m-%d %H:%M:%S"), ms = W.scanMs, actor_scan_ms = W.actorScanMs, examined = examined,
            panel = W.uid, player = W.player, camera = W.camera, queries = arr(tried), candidates = arr(views),
            active = active and active.path or nil, active_via = via, preview_classes = arr(cfg.PreviewClasses),
        })
    end
    if not W.noPreviewLogged and not W.previewSeen and now - W.openedMs >= K.WARD_NO_PREVIEW_SEC * 1000 then
        W.noPreviewLogged = true
        local near, seen = {}, {}
        for _, c in ipairs(list) do
            if (c.camera_dist or math.huge) <= K.WARD_NEAR_CM and not seen[tostring(c.class)] then
                seen[tostring(c.class)] = true
                near[#near + 1] = tostring(c.class)
            end
        end
        warn("[AbsruModel] wardrobe no preview actor classes=" .. (#near > 0 and table.concat(near, ",") or "-"))
    end
    if active == nil then
        return list, nil, via
    end
    local slot = W.slot
    local pathChanged = slot ~= nil and slot.path ~= active.path
    if slot == nil or slot.preview ~= (active.preview == true) then
        slot = { preview = active.preview == true, path = active.path, sig = active.sig, sinceMs = now, changes = 0 }
        W.slot = slot
        pathChanged = false
        warn("[AbsruModel] wardrobe active=" .. tostring(active.class) .. " path_changed=no via=" .. tostring(via)
            .. " dist=" .. tostring(active.camera_dist) .. " rendered=" .. tostring(active.rendered))
        pcall(wardScanLog, W, list, active, via, false)
    elseif pathChanged then
        W.pathChanges = W.pathChanges + 1
        slot.path = active.path
        warn("[AbsruModel] wardrobe active=" .. tostring(active.class) .. " path_changed=yes via=" .. tostring(via)
            .. " dist=" .. tostring(active.camera_dist) .. " rendered=" .. tostring(active.rendered))
    end
    if slot.sig ~= active.sig then
        slot.sig, slot.sinceMs, slot.changes = active.sig, now, slot.changes + 1
        W.sigChanges = W.sigChanges + 1
        pcall(wardScanLog, W, list, active, via, pathChanged)
    end
    W.active = { class = active.class, path = active.path, via = via, player = active.player,
        preview = active.preview == true, dist = active.camera_dist, rendered = active.rendered }
    if now - slot.sinceMs >= cfg.StableSec * 1000 and not W.bySig[slot.sig] then
        local ok, err = pcall(wardCapture, W, active, via)
        if not ok then
            W.bySig[slot.sig] = true
            noteError("wardrobe_capture", err)
        end
    end
    return list, active, via
end

-- Fallback close check (TASK-053): IsVisible / GetVisibility of the root userWidget.
-- IsInViewport is false on a visible KGUI panel: recorded, never used to close.
local function panelOpen(W)
    local widget = get(W.panel, "userWidget") or get(W.panel, "widget")
    if widget == nil then
        return nil, "no userWidget"
    end
    local open, via = nil, {}
    local okVp, inViewport = callMethod(widget, "IsInViewport")
    if okVp and type(inViewport) == "boolean" then
        via[#via + 1] = "IsInViewport=" .. tostring(inViewport)
    end
    local ok, visible = callMethod(widget, "IsVisible")
    if ok and type(visible) == "boolean" then
        via[#via + 1] = "IsVisible=" .. tostring(visible)
        open = visible
    end
    local okV, visibility = callMethod(widget, "GetVisibility")
    visibility = okV and tonumber(visibility) or nil
    if visibility ~= nil then
        via[#via + 1] = "GetVisibility=" .. visibility
        -- ESlateVisibility: 1 Collapsed, 2 Hidden.
        if visibility == 1 or visibility == 2 then
            open = false
        elseif open == nil then
            open = true
        end
    end
    return open, #via > 0 and table.concat(via, " ") or "no check"
end

local function wardClose(W, reason)
    W.open, W.closing, W.closeReason = false, true, reason
    W.gen = W.gen + 1
    wardMaybeClose(W)
end

local wardTick

-- gen: the open this tick chain belongs to; a reopen starts a new chain.
wardTick = function(gen)
    local W = S.W
    if W == nil or not W.open or S.disabled or gen ~= W.gen then
        return
    end
    local open, via = panelOpen(W)
    W.openCheck = via
    if open == false then
        W.closedPolls = W.closedPolls + 1
        if W.closedPolls >= K.WARD_CLOSE_POLLS then
            wardClose(W, "poll:" .. via)
            return
        end
    else
        W.closedPolls = 0
    end
    if open == nil and nowMs() - W.openedMs > K.WARD_OPEN_MAX_SEC * 1000 then
        wardClose(W, "timeout (" .. tostring(via) .. ")")
        return
    end
    local ok, err = pcall(wardScan, W, false)
    if not ok then
        noteError("wardrobe_scan", err)
    end
    schedule(cfg.ScanSec, function() wardTick(gen) end)
end

-- Only the root component opens the wardrobe: child components open first and share
-- the panel uid, the root's userWidget is named uid (TASK-018, TASK-053).
local function wardPanel(component)
    local W = S.W
    local uid = componentUid(component)
    if not cfg.PanelSet[uid] then
        return
    end
    local widgetName = objectName(get(component, "userWidget") or get(component, "widget"))
    if widgetName ~= uid then
        if W.open then
            W.childOpens = W.childOpens + 1
        else
            W.childOpensClosed = W.childOpensClosed + 1
            if W.childOpensClosed == K.WARD_ROOTLESS_OPENS and W.opens == 0 then
                warn("[AbsruModel] wardrobe no root uid=" .. uid .. " widget=" .. tostring(widgetName)
                    .. " child_opens=" .. W.childOpensClosed)
            end
        end
        return
    end
    if W.open then
        W.panel = component
        return
    end
    W.panel, W.uid, W.open, W.closing, W.closeReason = component, uid, true, false, nil
    W.opens, W.gen, W.closedPolls = W.opens + 1, W.gen + 1, 0
    W.openedMs = nowMs()
    W.slot, W.previewSeen, W.noPreviewLogged = nil, false, false
    if W.ctx == nil and type(GetContextObject) == "function" then
        local ok, value = pcall(GetContextObject)
        W.ctx = ok and value or nil
    end
    local gen = W.gen
    local list, active, via = wardScan(W, true)
    warn("[AbsruModel] wardrobe open candidates=" .. #list .. " active=" .. tostring(active and active.class or "nil")
        .. " via=" .. tostring(via))
    wardIndex(W)
    if not schedule(cfg.ScanSec, function() wardTick(gen) end) then
        W.open = false
    end
end

-- Close / Destroy of the same root component object closes the wardrobe.
local function wardPanelClose(component, method)
    local W = S.W
    if not W.open or component ~= W.panel then
        return
    end
    wardClose(W, "event:" .. tostring(method))
end

-- Driver -----------------------------------------------------------------------

local function probeLine(R)
    return "[AbsruModel] probe actor=" .. tostring(R.actor_class or "nil")
        .. " via=" .. tostring(R.actor_via or "none")
        .. " comps=" .. tostring(R.comps or 0)
        .. " skel=" .. tostring(R.skel_bones or 0)
        .. " leader=" .. tostring(R.leader or "nil")
        .. " gs=" .. tostring(R.gs or "missing")
        .. " copy=" .. tostring(R.copy or "fail")
        .. " obj=" .. tostring(R.obj or "none")
        .. " json=" .. tostring(S.dir) .. tostring(S.prefix) .. "probe_model.json"
end

local function finish(P, status)
    if P.done then
        return
    end
    P.done = true
    local R = P.result
    R.status, R.finished, R.errors = status, stamp("%Y-%m-%d %H:%M:%S"), S.errors
    writeProbe()
    warn(probeLine(R))
end

local runStage

runStage = function()
    local P = S.P
    if P == nil or P.done then
        return
    end
    if S.disabled then
        finish(P, "disabled")
        return
    end
    local R = P.result
    local stage = STAGES[P.index]
    if stage == nil then
        finish(P, "done")
        return
    end
    local name = stage[1]
    if not P.inStage then
        P.inStage = true
        R.stage = name
        R.stages[name] = "running"
        writeProbe()
    end
    local ok, result = pcall(stage[2], P, R)
    if ok and result == "again" then
        schedule(K.STEP_SEC, runStage)
        return
    end
    if not ok then
        noteError(name, result)
        R.stages[name] = "error: " .. clip(result)
    else
        R.stages[name] = result == false and "fail" or "ok"
    end
    P.inStage = false
    P.index = P.index + 1
    writeProbe()
    if STAGES[P.index] == nil then
        finish(P, "done")
        return
    end
    schedule(K.STAGE_SEC, runStage)
end

local waitPlayer

waitPlayer = function()
    local P = S.P
    if P == nil or P.done or S.disabled then
        return
    end
    P.waits = P.waits + 1
    local me = nil
    pcall(function() me = Game and Game.me end)
    if me ~= nil and get(me, "CppEntity") ~= nil then
        P.result.player_wait_s = P.waits * K.WAIT_SEC
        if not schedule(cfg.DelaySec, runStage) then
            finish(P, "timer failed")
        end
        return
    end
    if P.waits >= K.WAIT_TRIES then
        finish(P, "no player")
        return
    end
    schedule(K.WAIT_SEC, waitPlayer)
end

-- Arms the player wait once a timer exists: at Start ("start") or at the first
-- UIComponent.Open ("panel"). The ready line is written here, when Log already works.
local function arm(by)
    local P = S.P
    if S.armed or S.disabled or P == nil or P.done then
        return false
    end
    -- Wardrobe mode: the timer only proves that timers (and Log) work; no one-shot probe.
    if not schedule(K.WAIT_SEC, S.W ~= nil and function() end or waitPlayer, true) then
        return false
    end
    S.armed = true
    local R = P.result
    R.status = S.W ~= nil and "waiting for wardrobe panel" or "waiting for player"
    R.armed_by, R.armed_at = by, stamp("%Y-%m-%d %H:%M:%S")
    writeProbe()
    warn("[AbsruModel] ready armed_by=" .. tostring(by) .. " dir=" .. S.dir .. S.prefix
        .. " delay=" .. tostring(cfg.DelaySec) .. " meshes=" .. tostring(cfg.GeometryMeshes)
        .. " textures=" .. tostring(cfg.Textures)
        .. (S.W ~= nil and (" wardrobe=true panels=" .. table.concat(S.W.panels, ",")) or ""))
    return true
end

-- Called from the UIComponent.Open hook in Init.lua; cheap after the first arming
-- unless the wardrobe mode watches for its panels.
function M.OnPanelOpen(component)
    if not S.started or S.disabled then
        return
    end
    if not S.armed then
        local ok, err = pcall(arm, "panel")
        if not ok then
            noteError("arm", err)
        end
    end
    if S.W ~= nil and S.armed and component ~= nil then
        local ok, err = pcall(wardPanel, component)
        if not ok then
            noteError("wardrobe_open", err)
        end
    end
end

-- Called from the UIComponent Close/Destroy/OnDestroy/Dispose wrapper in Init.lua (TASK-053).
function M.OnPanelClose(component, method)
    if S.W == nil or S.disabled or component == nil then
        return
    end
    local ok, err = pcall(wardPanelClose, component, method)
    if not ok then
        noteError("wardrobe_close", err)
    end
end

-- diag: the started AbsruDiagnostics module (EncodeJson, JsonArray).
function M.Start(loader, runtimeFixes, version, diag)
    if S.started then
        return not S.disabled
    end
    S.started = true
    if type(diag) ~= "table" or type(diag.EncodeJson) ~= "function" then
        return disable("AbsruDiagnostics is not running")
    end
    S.diag, S.encode = diag, diag.EncodeJson
    local flags = type(loader) == "table" and type(loader.DevFlags) == "table" and loader.DevFlags.ModelExport
    if type(flags) ~= "table" then
        return disable("DevFlags.ModelExport is not a table")
    end
    cfg.DelaySec = tonumber(flags.DelaySec) or cfg.DelaySec
    cfg.GeometryMeshes = math.max(0, math.floor(tonumber(flags.GeometryMeshes) or cfg.GeometryMeshes))
    cfg.FrameBudgetMs = tonumber(flags.FrameBudgetMs) or cfg.FrameBudgetMs
    cfg.Mode = flags.Probe == false and "full (not implemented, probe runs)" or "probe"
    cfg.Textures = flags.Textures == true
    cfg.MipWaitMs = tonumber(flags.MipWaitMs) or cfg.MipWaitMs
    cfg.Wardrobe = flags.Wardrobe == true
    if cfg.Wardrobe then
        local panels = {}
        cfg.PanelSet = {}
        for _, uid in ipairs(type(flags.WardrobePanels) == "table" and flags.WardrobePanels or cfg.WardrobePanels) do
            panels[#panels + 1] = tostring(uid)
            cfg.PanelSet[tostring(uid)] = true
        end
        cfg.WardrobePanels = panels
        cfg.ScanSec = math.max(0.25, tonumber(flags.ScanSec) or cfg.ScanSec)
        cfg.StableSec = math.max(0, tonumber(flags.StableSec) or cfg.StableSec)
        cfg.MaxFiles = tonumber(flags.MaxFiles) or cfg.MaxFiles
        cfg.MaxMB = tonumber(flags.MaxMB) or cfg.MaxMB
        local previews = {}
        cfg.PreviewSet = {}
        for _, class in ipairs(type(flags.PreviewClasses) == "table" and flags.PreviewClasses or cfg.PreviewClasses) do
            previews[#previews + 1] = tostring(class)
            cfg.PreviewSet[tostring(class)] = true
        end
        cfg.PreviewClasses = previews
    end
    if cfg.Textures then
        for index, stage in ipairs(STAGES) do
            if stage[1] == "geometry" then
                table.insert(STAGES, index, TEXTURES_STAGE)
                break
            end
        end
    end

    local library = importSafe("LuaFunctionLibrary")
    if library == nil or type(library.SaveStringContentToFile) ~= "function" then
        return disable("LuaFunctionLibrary.SaveStringContentToFile unavailable")
    end
    S.save = library.SaveStringContentToFile
    S.paths = importSafe("BlueprintPathsLibrary")
    local root = type(loader) == "table" and loader.Root or nil
    if type(root) ~= "string" or root == "" then
        return disable("Loader.Root unavailable")
    end
    -- Root is "<Saved>//Mods/": collapse doubled slashes for the file API.
    local base = (root:gsub("(.)//+", "%1/"))
    local token = "model " .. tostring(stamp("%Y%m%d-%H%M%S") or nowMs()) .. "\n"
    local function tryDirectory(directory, prefix)
        local okSave, result = pcall(S.save, token, directory .. prefix .. "model-state.txt")
        if not okSave or result == false then
            return false
        end
        local load = library.LoadFile
        if type(load) ~= "function" then
            return true
        end
        local okLoad, back = pcall(load, directory .. prefix .. "model-state.txt")
        return okLoad and type(back) == "string" and back:find(token, 1, true) ~= nil
    end
    if tryDirectory(base .. "logs/model/", "") then
        S.dir, S.prefix = base .. "logs/model/", ""
    elseif tryDirectory(base .. "logs/", "model-") then
        S.dir, S.prefix = base .. "logs/", "model-"
    else
        return disable("cannot write to " .. base .. "logs/model/")
    end
    S.bytes = 0
    S.P = {
        index = 1, waits = 0, lib = {}, comps = {}, owners = {},
        result = {
            version = tostring(version), started = stamp("%Y-%m-%d %H:%M:%S"), mode = cfg.Mode,
            dir = S.dir, prefix = S.prefix, status = "waiting for timer", stages = {},
            config = { DelaySec = cfg.DelaySec, GeometryMeshes = cfg.GeometryMeshes, FrameBudgetMs = cfg.FrameBudgetMs,
                Textures = cfg.Textures, MipWaitMs = cfg.MipWaitMs },
        },
    }
    if cfg.Wardrobe then
        local config = S.P.result.config
        config.Wardrobe, config.WardrobePanels, config.ScanSec = true, arr(cfg.WardrobePanels), cfg.ScanSec
        config.StableSec, config.MaxFiles, config.MaxMB = cfg.StableSec, cfg.MaxFiles, cfg.MaxMB
        config.PreviewClasses = arr(cfg.PreviewClasses)
        S.W = {
            started = stamp("%Y-%m-%d %H:%M:%S"), panels = cfg.WardrobePanels, opens = 0, open = false, scans = 0,
            actors = {}, rejected = {}, costumes = {}, bySig = {}, names = {}, queue = {}, known = {}, fileNames = {},
            total = { files = 0, bytes = 0 }, share = {},
            childOpens = 0, childOpensClosed = 0, pathChanges = 0, sigChanges = 0, gen = 0, closedPolls = 0,
            scanLog = {},
        }
    end
    writeProbe()
    -- No timer yet is the normal case at load: OnPanelOpen arms it later.
    arm("start")
    return true
end

M.State = S
M.Config = cfg

return M
