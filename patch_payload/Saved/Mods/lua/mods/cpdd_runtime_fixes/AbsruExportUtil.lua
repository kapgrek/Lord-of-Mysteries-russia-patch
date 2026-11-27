-- Shared helpers of the dev-only export modules (TASK-018 AbsruAssetExport,
-- TASK-050 AbsruModelProbe). Pure functions over slua values: no state, no
-- files. Every engine call is protected; out-of-range values come back as nil.
-- Moved here verbatim from AbsruAssetExport.lua (TASK-050 step 1).

local U = {}

local TEXT_MAX = 300
local KEYS_MAX = 200
U.TEXT_MAX, U.KEYS_MAX = TEXT_MAX, KEYS_MAX
U.MATERIAL_ARRAYS = { "ScalarParameterValues", "VectorParameterValues", "TextureParameterValues" }

local clock = os.clock

local function nowMs()
    return clock() * 1000
end

local function stamp(format)
    local ok, value = pcall(os.date, format)
    return ok and type(value) == "string" and value or nil
end

-- Same channel as AbsruDiagnostics: Log.Info reaches C7.log as "LuaLog: ReleaseLog:".
local function warn(message)
    local text = tostring(message)
    local okLog, gameLog = pcall(function() return Log or LaunchLog end)
    if okLog and gameLog ~= nil and type(gameLog.Info) == "function" and pcall(gameLog.Info, text) then
        return
    end
    local ok, logger = pcall(function() return LuaCLogger end)
    if ok and logger ~= nil and type(logger.Warning) == "function" then
        pcall(logger.Warning, text)
    end
end

local function clip(text)
    text = tostring(text)
    if #text > TEXT_MAX then
        return text:sub(1, TEXT_MAX) .. "..."
    end
    return text
end

local function importSafe(name)
    if type(import) ~= "function" then
        return nil
    end
    local ok, result = pcall(import, name)
    return ok and result or nil
end

local function get(owner, key)
    if owner == nil then
        return nil
    end
    local ok, value = pcall(function() return owner[key] end)
    if ok then
        return value
    end
    return nil
end

-- Returns ok, result, err: ok=false when the method is missing or raised.
local function callMethod(owner, name, ...)
    local method = get(owner, name)
    if type(method) ~= "function" then
        return false, nil, "missing"
    end
    local ok, result = pcall(method, owner, ...)
    if not ok then
        return false, nil, clip(result)
    end
    return true, result
end

local function objectPath(object)
    local ok, result = callMethod(object, "GetPathName")
    return ok and result ~= nil and tostring(result) or nil
end

local function objectName(object)
    local ok, result = callMethod(object, "GetName")
    return ok and result ~= nil and tostring(result) or nil
end

local function className(object)
    local ok, class = callMethod(object, "GetClass")
    if not ok or class == nil then
        return nil
    end
    return objectName(class)
end

-- slua TArray (0-based Num/Get) or a plain Lua table (same helpers as Init.lua).
local function count(array)
    if type(array) == "table" then
        return #array
    end
    local ok, value = pcall(function() return array:Num() end)
    return ok and tonumber(value) or 0
end

local function item(array, index)
    if type(array) == "table" then
        return array[index + 1]
    end
    local ok, value = pcall(function() return array:Get(index) end)
    return ok and value or nil
end

-- A JSON-friendly view of an engine value: UObject -> path/class, struct -> X/Y/R/G/B/A.
local function describe(value)
    local valueType = type(value)
    if valueType == "nil" or valueType == "boolean" or valueType == "number" then
        return value
    elseif valueType == "string" then
        return clip(value)
    elseif valueType == "function" then
        return "<function>"
    end
    local path = objectPath(value)
    if path ~= nil then
        return { path = path, class = className(value) }
    end
    local out, any = {}, false
    for _, key in ipairs({ "X", "Y", "Z", "W", "R", "G", "B", "A", "Left", "Top", "Right", "Bottom" }) do
        local field = get(value, key)
        if type(field) == "number" then
            out[key] = field
            any = true
        end
    end
    if any then
        return out
    end
    return "<" .. valueType .. " " .. clip(tostring(value)) .. ">"
end

-- slua keeps readable properties in metatable[".get"] (docs/LESSONS.md, TASK-008).
local function metaKeys(value)
    local keys, seen = {}, {}
    local function add(tableValue, prefix)
        if type(tableValue) ~= "table" then
            return
        end
        for key in pairs(tableValue) do
            if type(key) == "string" and not seen[prefix .. key] and #keys < KEYS_MAX then
                seen[prefix .. key] = true
                keys[#keys + 1] = prefix .. key
            end
        end
    end
    local ok, meta = pcall(getmetatable, value)
    local depth = 0
    while ok and type(meta) == "table" and depth < 6 do
        add(meta, "")
        add(rawget(meta, ".get"), "get:")
        local index = rawget(meta, "__index")
        if type(index) == "table" and index ~= meta then
            add(index, "")
        end
        depth = depth + 1
        meta = rawget(meta, "__parent") or rawget(meta, "__base") or rawget(meta, "__super")
    end
    table.sort(keys)
    return keys
end

-- Iterates a UObject / container through its slua __pairs (LuaJIT's pairs()
-- ignores __pairs without 5.2 compat, so the metamethod is called directly).
-- visit(key, value) returning true stops; returns an error text or nil.
local function eachPair(value, limit, visit)
    local ok, result = pcall(function()
        local meta = getmetatable(value)
        local iterate = type(meta) == "table" and rawget(meta, "__pairs") or nil
        local fn, state, key
        if type(iterate) == "function" then
            fn, state, key = iterate(value)
        else
            fn, state, key = pairs(value)
        end
        local steps = 0
        while steps < limit do
            local nextKey, nextValue = fn(state, key)
            if nextKey == nil or visit(nextKey, nextValue) == true then
                break
            end
            key = nextKey
            steps = steps + 1
        end
    end)
    return not ok and clip(result) or nil
end

local function pairsDump(value, limit)
    local entries = {}
    local err = eachPair(value, limit, function(key, item)
        entries[#entries + 1] = { key = describe(key), value = describe(item) }
    end)
    return { count = #entries, entries = entries, error = err }
end

-- describe() plus the first items of a TArray / TMap.
local function expand(value)
    local valueType = type(value)
    if valueType ~= "userdata" and valueType ~= "table" then
        return describe(value)
    end
    local out = { value = describe(value) }
    local n = count(value)
    if n > 0 then
        out.count = n
        out.items = {}
        for index = 0, math.min(n, 5) - 1 do
            out.items[#out.items + 1] = describe(item(value, index))
        end
    end
    if objectPath(value) == nil then
        local dump = pairsDump(value, 5)
        if dump.count > 0 then
            out.pairs = dump.entries
        end
    end
    return out
end

local function shortName(path)
    if path == nil then
        return nil
    end
    return tostring(path):match("([^/%.:]+)$") or tostring(path)
end

local function safeName(name)
    return (tostring(name):gsub("[^%w%-%._]", "_"))
end

local function toBool(value)
    if type(value) == "boolean" then
        return value
    elseif type(value) == "number" then
        return value ~= 0
    end
    return nil
end

local function mb(bytes)
    return math.floor(bytes / 104857.6 + 0.5) / 10
end

local function textureSize(texture)
    for _, pair in ipairs({
        { "Blueprint_GetSizeX", "Blueprint_GetSizeY" }, { "GetSizeX", "GetSizeY" },
        { "GetSurfaceWidth", "GetSurfaceHeight" },
    }) do
        local okX, x = callMethod(texture, pair[1])
        local okY, y = callMethod(texture, pair[2])
        if okX and okY and tonumber(x) and tonumber(y) and tonumber(x) > 0 then
            return math.floor(tonumber(x)), math.floor(tonumber(y)), pair[1]
        end
    end
    return nil, nil, "none"
end

-- onValue(field, name, value) sees the raw parameter value (texture objects).
local function materialParams(material, onValue)
    local out = {}
    for _, field in ipairs(U.MATERIAL_ARRAYS) do
        local array = get(material, field)
        local list = {}
        for index = 0, count(array) - 1 do
            local entry = item(array, index)
            local info = get(entry, "ParameterInfo")
            local name = get(info, "Name") or get(entry, "ParameterName")
            local value = get(entry, "ParameterValue")
            local paramName = name ~= nil and tostring(name) or "?"
            list[#list + 1] = { name = paramName, value = describe(value) }
            if onValue ~= nil then
                onValue(field, paramName, value)
            end
        end
        out[field] = { type = type(array), count = count(array), values = list }
    end
    return out
end

local function loadObject(path)
    local tried = {}
    for _, loader in ipairs({
        { "slua.loadObject", function() return slua.loadObject(path) end },
        { "LoadObject", function() return LoadObject(path) end },
        { "UE4.LoadObject", function() return UE4.LoadObject(path) end },
    }) do
        local ok, value = pcall(loader[2])
        if ok and value ~= nil then
            return value, loader[1]
        end
        tried[#tried + 1] = loader[1] .. ": " .. (ok and "nil" or clip(value))
    end
    return nil, table.concat(tried, "; ")
end

U.nowMs = nowMs
U.stamp = stamp
U.warn = warn
U.clip = clip
U.importSafe = importSafe
U.get = get
U.callMethod = callMethod
U.objectPath = objectPath
U.objectName = objectName
U.className = className
U.count = count
U.item = item
U.describe = describe
U.metaKeys = metaKeys
U.eachPair = eachPair
U.pairsDump = pairsDump
U.expand = expand
U.shortName = shortName
U.safeName = safeName
U.toBool = toBool
U.mb = mb
U.textureSize = textureSize
U.materialParams = materialParams
U.loadObject = loadObject

return U
