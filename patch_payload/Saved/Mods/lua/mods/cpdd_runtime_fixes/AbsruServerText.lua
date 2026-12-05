-- AbsoluteRU server text collector (TASK-063, stage 1).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and ServerTextCorpus = true. Without the flag nothing is loaded,
-- nothing is wrapped and nothing is written.
--
-- Why: quest asides ("Name: line" at the bottom of the screen), NPC bubbles and black-screen
-- subtitles arrive from the server as ready Chinese text (RetMsgFlowchartSay and friends in
-- Gameplay/NetEntities/Comps/FlowchartActionComponent). They are in no client data, so the
-- only way to get the corpus is to catch every message as it arrives and keep it across
-- sessions. The harvest script (tools/ServerTextHarvest.ps1) copies the corpus out of the game.
--
-- What it wraps (class methods, names from the game's bytecode, not guessed):
--   FlowchartActionComponent.RetMsgFlowchartSay (13 params with self), PlaySingleBlackScreenSubtitles,
--   PlayMultiBlackScreenSubtitles, OnMsgChangeTaskStepDescription, OnMsgPlayNoCutDialog.
--   Arguments are walked (depth <= 3, <= 200 nodes); every string with CJK becomes a record with
--   the scalar arguments, the say type (SAY_TEXT_TYPE name matched against the arguments), the
--   speaker name (NpcInfo row of a numeric argument), scalar quest fields of Game.QuestSystem and
--   inShards (runtimeFixes.lookupGeminiText).
--   TableDataManager.GetLangStr is observed only while RetMsgFlowchartSay runs: index / result of
--   the first calls are attached to the record ("lang") to check that the server sends raw text.
--
-- Placement: the class hooks register with priority 999000 (below the data repair 1000000).
-- Records are built before the original runs and written after it (pcall, results unchanged).
--
-- Corpus across sessions: seen.txt keeps one hash per text ever written; a text that is in
-- seen.txt is counted as "dup" and not written again. If LoadFile cannot read the previous state,
-- dedup is per session only and the corpus file is named by the session time so no earlier part
-- is overwritten.
--
-- Limits: ServerTextMaxRecords (5000) records per session; files rewritten at most every
-- ServerTextFlushSec (2 s); one hook call spends at most ServerTextBudgetMs (2 ms) on walking.
--
-- Output (files only, LuaFunctionLibrary.SaveStringContentToFile) in <Saved>/Mods/logs/server_text/:
--   corpus-NNN.jsonl (or corpus-<time>.jsonl)  records, a new part each session, rolled at 512 KB
--   seen.txt                                   hashes of every text in the corpus
--   server_text_state.txt                      counters per hook (installed / calls / cjk / records ...)
--   server_text_quest_keys.txt                 keys and types of Game.QuestSystem (once per session)
--   server_text_load.txt / server_text_error.txt

local M = { COLLECTOR = "v1" }
local S = {
    started = false, disabled = false, armed = false,
    budgetMs = 2, maxRecords = 5000, flushMs = 2000, maxDepth = 3, nodeCap = 200,
}

local CJK = "[\228-\233][\128-\191][\128-\191]"
local K = {
    PRIORITY = 999000,
    OUTER_PRIORITY = 3000000,
    MARKER = "__absruServerText",
    PART_CAP = 512 * 1024,
    TEXT_CAP = 4000,
    LANG_CALLS = 4,
    QUEST_FIELDS = 16,
}

local CLASS_MODULE = "Gameplay.NetEntities.Comps.FlowchartActionComponent"
local CLASS_SYMBOL = "FlowchartActionComponent"
local METHODS = { "RetMsgFlowchartSay", "PlaySingleBlackScreenSubtitles", "PlayMultiBlackScreenSubtitles",
    "OnMsgChangeTaskStepDescription", "OnMsgPlayNoCutDialog" }
local SAY_METHOD = "RetMsgFlowchartSay"
local CONST_MODULE = "Shared.Const.FlowchartConst"
local LANG_MODULE = "Framework.Utils.LuaCommon.Managers.TableDataManager"

local clock = os.clock
local function nowMs()
    return clock() * 1000
end

local function stamp(fmt)
    local ok, value = pcall(os.date, fmt or "%Y-%m-%d %H:%M:%S")
    return ok and type(value) == "string" and value or tostring(math.floor(nowMs()))
end

local function pack(...)
    return { n = select("#", ...), ... }
end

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
    return ok and type(result) == "string" and result ~= "" and result or nil
end

S.errors = {}
local function noteError(where, err)
    S.errorCount = (S.errorCount or 0) + 1
    if #S.errors < 50 then
        S.errors[#S.errors + 1] = stamp() .. " " .. tostring(where) .. ": " .. tostring(err)
    end
    writeFile("server_text_error.txt", "[AbsruServerText] errors=" .. tostring(S.errorCount) .. "\n"
        .. table.concat(S.errors, "\n") .. "\n")
end

-- JSON -------------------------------------------------------------------------

-- Byte-keyed (34 = quote, 92 = backslash) so VerifyPatch's quote heuristic stays balanced.
local ESC = { [34] = "\\\"", [92] = "\\\\", [10] = "\\n", [13] = "\\r", [9] = "\\t" }
local function jstr(text)
    return "\"" .. tostring(text):gsub("[%c\"\\]", function(c)
        local b = c:byte()
        return ESC[b] or string.format("\\u%04x", b)
    end) .. "\""
end

local function keyStr(key)
    if type(key) == "number" then
        if key == math.floor(key) and math.abs(key) < 2 ^ 53 then
            return string.format("%.0f", key)
        end
        return string.format("%.17g", key)
    end
    return tostring(key)
end

local function cut(text, cap)
    if #text <= cap then
        return text
    end
    local n = cap
    while n > 0 and text:byte(n + 1) ~= nil and text:byte(n + 1) >= 128 and text:byte(n + 1) < 192 do
        n = n - 1
    end
    return text:sub(1, n) .. "...[" .. #text .. "b]"
end

local function scalarJson(value)
    local t = type(value)
    if t == "number" then
        return keyStr(value)
    elseif t == "boolean" then
        return tostring(value)
    elseif t == "nil" then
        return "null"
    end
    return jstr(cut(tostring(value), 200))
end

-- Hash: two polynomial hashes in doubles (exact below 2^53), no bit library needed.
local function hashText(text)
    local h1, h2 = 5381, 7
    for i = 1, #text do
        local b = text:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 131 + b) % 4294967291
    end
    return string.format("%08x%08x%x", h1, h2, #text)
end

-- Context -------------------------------------------------------------------------

local function lookup(text)
    local fn = type(S.rf) == "table" and S.rf.lookupGeminiText or nil
    if type(fn) ~= "function" then
        return nil, nil
    end
    local ok, result = pcall(fn, text)
    if not ok then
        return nil, nil
    end
    return type(result) == "string" and result ~= text, result
end

local function sayTypeNames(packed)
    local types = S.sayTypes
    if type(types) ~= "table" then
        return nil
    end
    local out = {}
    for i = 2, math.min(packed.n, 13) do
        local value = packed[i]
        if type(value) == "number" or type(value) == "string" then
            for name, typeValue in pairs(types) do
                if typeValue == value then
                    out[#out + 1] = jstr("arg" .. tostring(i - 1) .. "=" .. tostring(name))
                end
            end
        end
    end
    return #out > 0 and ("[" .. table.concat(out, ",") .. "]") or nil
end

local function npcRow(id)
    local tableData = nil
    pcall(function() tableData = Game and Game.TableData end)
    if tableData == nil then
        return nil
    end
    local getter = nil
    pcall(function() getter = tableData.GetNpcInfoDataRow end)
    if type(getter) ~= "function" then
        return nil
    end
    local ok, row = pcall(getter, id)
    if not ok or type(row) ~= "table" then
        ok, row = pcall(getter, tableData, id)
    end
    return ok and type(row) == "table" and row or nil
end

-- Speaker: NpcInfo row name of a numeric argument (template id); string arguments stay in "args".
local function speakerJson(packed)
    local out = {}
    for i = 2, math.min(packed.n, 13) do
        local value = packed[i]
        if type(value) == "number" and value >= 1000 and value == math.floor(value) then
            local row = npcRow(value)
            if row ~= nil then
                local name, title = nil, nil
                pcall(function() name = row.Name; title = row.Title end)
                out[#out + 1] = "{\"arg\":" .. tostring(i - 1) .. ",\"id\":" .. keyStr(value)
                    .. (type(name) == "string" and (",\"name\":" .. jstr(cut(name, 200))) or "")
                    .. (type(title) == "string" and title ~= "" and (",\"title\":" .. jstr(cut(title, 200))) or "")
                    .. "}"
                if #out >= 2 then
                    break
                end
            end
        end
    end
    return #out > 0 and ("[" .. table.concat(out, ",") .. "]") or nil
end

local function questSystem()
    local system = nil
    pcall(function() system = Game and Game.QuestSystem end)
    return system
end

-- Scalar fields of Game.QuestSystem whose name mentions quest / ring / step / task.
local function questJson()
    local system = questSystem()
    if type(system) ~= "table" then
        return nil
    end
    local out = {}
    pcall(function()
        for key, value in next, system do
            if #out >= K.QUEST_FIELDS then
                break
            end
            local t = type(value)
            if type(key) == "string" and (t == "number" or t == "string" or t == "boolean")
                and (key:find("[Qq]uest") or key:find("[Rr]ing") or key:find("[Ss]tep") or key:find("[Tt]ask")) then
                out[#out + 1] = jstr(key) .. ":" .. scalarJson(value)
            end
        end
    end)
    return #out > 0 and ("{" .. table.concat(out, ",") .. "}") or nil
end

-- Once per session: what Game.QuestSystem holds, so the next iteration can pick exact getters.
local function noteQuestKeys()
    if S.questKeysWritten then
        return
    end
    local system = questSystem()
    if system == nil then
        return
    end
    S.questKeysWritten = true
    local lines = { "[AbsruServerText] Game.QuestSystem type=" .. type(system) .. " at=" .. stamp() }
    pcall(function()
        local seen = {}
        local function add(source, prefix)
            for key, value in next, source do
                if #lines > 600 then
                    return
                end
                local name = prefix .. keyStr(key)
                if not seen[name] then
                    seen[name] = true
                    local t = type(value)
                    local shown = (t == "number" or t == "boolean") and tostring(value)
                        or (t == "string" and cut(value, 80)) or t
                    lines[#lines + 1] = name .. "\t" .. t .. "\t" .. shown
                end
            end
        end
        if type(system) == "table" then
            add(system, "")
            local mt = getmetatable(system)
            local index = type(mt) == "table" and rawget(mt, "__index") or nil
            if type(index) == "table" then
                add(index, "class.")
            end
        end
    end)
    writeFile("server_text_quest_keys.txt", table.concat(lines, "\n") .. "\n")
end

-- Records --------------------------------------------------------------------------

local function hookInfo(name)
    local info = S.hooks[name]
    if info == nil then
        info = { status = "pending", calls = 0, cjk = 0, records = 0, dups = 0, aborted = 0, maxMs = 0,
            inShards = 0, lang = 0 }
        S.hooks[name] = info
        S.hookOrder[#S.hookOrder + 1] = name
    end
    return info
end

local function argsJson(packed)
    local out = {}
    local self = packed[1]
    if type(self) == "table" then
        for _, key in ipairs({ "__cname", "eid", "uid", "id", "ID" }) do
            local value = nil
            pcall(function() value = rawget(self, key) end)
            local t = type(value)
            if t == "number" or (t == "string" and #value <= 120) then
                out[#out + 1] = jstr("self." .. key) .. ":" .. scalarJson(value)
            end
        end
    end
    for i = 2, math.min(packed.n, 16) do
        local value = packed[i]
        local t = type(value)
        local name = "arg" .. tostring(i - 1)
        if t == "number" or t == "boolean" or t == "nil" then
            out[#out + 1] = jstr(name) .. ":" .. scalarJson(value)
        elseif t == "string" then
            out[#out + 1] = jstr(name) .. ":" .. (value:find(CJK) and jstr("<cjk>") or scalarJson(value))
        else
            out[#out + 1] = jstr(name) .. ":" .. jstr("<" .. t .. ">")
        end
    end
    return "{" .. table.concat(out, ",") .. "}"
end

local walk
walk = function(C, value, path, depth)
    if C.aborted then
        return
    end
    C.nodes = C.nodes + 1
    if C.nodes > S.nodeCap or nowMs() > C.deadline then
        C.aborted = true
        return
    end
    local t = type(value)
    if t == "string" then
        if value:find(CJK) then
            C.texts[#C.texts + 1] = { path = path, text = value }
        end
    elseif t == "table" then
        if depth > S.maxDepth or C.visited[value] then
            return
        end
        C.visited[value] = true
        for key, child in next, value do
            if C.aborted then
                break
            end
            local kt = type(child)
            if kt == "string" or kt == "table" then
                walk(C, child, path .. "." .. keyStr(key), depth + 1)
            end
        end
    end
end

local function append(line)
    S.lines[#S.lines + 1] = line
    S.bytes = S.bytes + #line
    S.dirty = true
end

-- Before the original: collect CJK strings and the context that does not depend on the call.
local function collect(hook, packed)
    local info = hookInfo(hook)
    info.calls = info.calls + 1
    local started = nowMs()
    local C = { hook = hook, packed = packed, nodes = 0, visited = {}, aborted = false, texts = {},
        deadline = started + S.budgetMs, lang = {} }
    for i = 2, packed.n do
        if C.aborted then
            break
        end
        walk(C, packed[i], "arg" .. tostring(i - 1), 1)
    end
    if C.aborted then
        info.aborted = info.aborted + 1
    end
    local elapsed = nowMs() - started
    if elapsed > info.maxMs then
        info.maxMs = elapsed
    end
    return C
end

-- After the original: write the records (new texts only).
local function commit(C)
    local info = hookInfo(C.hook)
    if #C.lang > 0 then
        info.lang = info.lang + 1
    end
    local shared = nil
    for _, item in ipairs(C.texts) do
        info.cjk = info.cjk + 1
        local hash = hashText(item.text)
        if S.seen[hash] then
            info.dups = info.dups + 1
        elseif S.records >= S.maxRecords then
            S.limitHits = S.limitHits + 1
        else
            S.seen[hash] = true
            S.newSeen[#S.newSeen + 1] = hash
            S.records = S.records + 1
            info.records = info.records + 1
            if shared == nil then
                local parts = { ",\"args\":", argsJson(C.packed) }
                local sayTypes = sayTypeNames(C.packed)
                if sayTypes then
                    parts[#parts + 1] = ",\"type\":" .. sayTypes
                end
                local speaker = speakerJson(C.packed)
                if speaker then
                    parts[#parts + 1] = ",\"speaker\":" .. speaker
                end
                local quest = questJson()
                if quest then
                    parts[#parts + 1] = ",\"quest\":" .. quest
                end
                if #C.lang > 0 then
                    parts[#parts + 1] = ",\"lang\":[" .. table.concat(C.lang, ",") .. "]"
                end
                shared = table.concat(parts)
            end
            local inShards, translated = lookup(item.text)
            if inShards then
                info.inShards = info.inShards + 1
            end
            local line = "{\"at\":" .. jstr(stamp())
                .. ",\"session\":" .. jstr(S.partName)
                .. ",\"hook\":" .. jstr(C.hook)
                .. ",\"path\":" .. jstr(item.path)
                .. ",\"s\":" .. jstr(cut(item.text, K.TEXT_CAP))
                .. ",\"inShards\":" .. tostring(inShards == true)
                .. (inShards and (",\"tr\":" .. jstr(cut(translated, 600))) or "")
                .. shared .. "}\n"
            append(line)
        end
    end
end

-- GetLangStr probe (only while RetMsgFlowchartSay runs) ------------------------------

local function noteLang(index, results)
    local C = S.current
    if C == nil or #C.lang >= K.LANG_CALLS then
        return
    end
    local result = results[1]
    C.lang[#C.lang + 1] = "{\"i\":" .. scalarJson(index) .. ",\"itype\":" .. jstr(type(index))
        .. ",\"r\":" .. scalarJson(result) .. ",\"rtype\":" .. jstr(type(result)) .. "}"
end

local function installLang(manager)
    if type(manager) ~= "table" or S.langHook == "installed" then
        return
    end
    local original = manager.GetLangStr
    if type(original) ~= "function" or S.ours[original] then
        return
    end
    local function tail(index, ...)
        if S.current ~= nil then
            local ok, err = pcall(noteLang, index, pack(...))
            if not ok then
                noteError("GetLangStr", err)
            end
        end
        return ...
    end
    local wrapper = function(self, index, ...)
        return tail(index, original(self, index, ...))
    end
    S.ours[wrapper] = true
    manager.GetLangStr = wrapper
    S.langHook = "installed"
    S.dirty = true
end

local function installLangLate()
    if S.langHook == "installed" then
        return
    end
    local manager = rawget(_G, "TableDataManager")
    if type(manager) ~= "table" then
        pcall(function() manager = Game and Game.TableDataManager end)
    end
    if type(manager) == "table" then
        installLang(manager)
    end
end

-- Class hooks ---------------------------------------------------------------------------

local function observeBefore(hook, packed)
    if S.disabled then
        return nil
    end
    local ok, result = pcall(collect, hook, packed)
    if not ok then
        noteError(hook, result)
        return nil
    end
    return result
end

local function observeAfter(C)
    if C == nil or S.disabled then
        return
    end
    local ok, err = pcall(commit, C)
    if not ok then
        noteError(C.hook .. " commit", err)
    end
    pcall(noteQuestKeys)
    M.FlushMaybe(false)
end

local function installMethod(class, method)
    local hook = CLASS_SYMBOL .. "." .. method
    local info = hookInfo(hook)
    local done = rawget(class, K.MARKER)
    if type(done) ~= "table" then
        done = {}
        rawset(class, K.MARKER, done)
    end
    if done[method] then
        return
    end
    local original = class[method]
    if type(original) ~= "function" then
        info.status = "no_method"
        return
    end
    if S.ours[original] then
        done[method] = true
        return
    end
    local isSay = method == SAY_METHOD
    local unpackFn = unpack or table.unpack
    -- The original runs in pcall so the record is written even if it fails; its error is re-raised.
    local wrapper = function(...)
        local packed = pack(...)
        local C = observeBefore(hook, packed)
        if isSay and C ~= nil then
            pcall(installLangLate)
            S.current = C
        end
        local results = pack(pcall(original, ...))
        if isSay then
            S.current = nil
        end
        observeAfter(C)
        if not results[1] then
            error(results[2], 0)
        end
        return unpackFn(results, 2, results.n)
    end
    S.ours[wrapper] = true
    class[method] = wrapper
    done[method] = true
    info.status = "installed"
    S.dirty = true
end

local function findClass(value, environment)
    if type(value) == "table" and type(rawget(value, CLASS_SYMBOL)) == "table" then
        return value[CLASS_SYMBOL]
    end
    if type(environment) == "table" and type(environment[CLASS_SYMBOL]) == "table" then
        return environment[CLASS_SYMBOL]
    end
    local global = rawget(_G, CLASS_SYMBOL)
    if type(global) == "table" then
        return global
    end
    if type(value) == "table" and type(value[SAY_METHOD]) == "function" then
        return value
    end
    return nil
end

local function installClass(value, environment)
    local class = findClass(value, environment)
    if type(class) ~= "table" then
        for _, method in ipairs(METHODS) do
            local info = hookInfo(CLASS_SYMBOL .. "." .. method)
            if info.status == "pending" then
                info.status = "no_class"
            end
        end
        return
    end
    local okName, cname = pcall(function() return rawget(class, "__cname") end)
    S.className = okName and cname ~= nil and tostring(cname) or "-"
    for _, method in ipairs(METHODS) do
        local ok, err = pcall(installMethod, class, method)
        if not ok then
            hookInfo(CLASS_SYMBOL .. "." .. method).status = "error"
            noteError("install " .. method, err)
        end
    end
    -- SAY_TEXT_TYPE may also be reachable from the module environment
    if S.sayTypes == nil and type(environment) == "table" and type(environment.SAY_TEXT_TYPE) == "table" then
        S.sayTypes = environment.SAY_TEXT_TYPE
    end
end

local function captureConst(value, environment)
    for _, source in ipairs({ value, environment }) do
        if type(source) == "table" and type(source.SAY_TEXT_TYPE) == "table" then
            S.sayTypes = source.SAY_TEXT_TYPE
            S.sayTypesFrom = "FlowchartConst"
            return
        end
    end
end

-- Flush ------------------------------------------------------------------------------------------

local function stateText()
    local typeNames = {}
    if type(S.sayTypes) == "table" then
        for name, value in pairs(S.sayTypes) do
            typeNames[#typeNames + 1] = tostring(name) .. "=" .. tostring(value)
        end
        table.sort(typeNames)
    end
    local out = {
        "[AbsruServerText] " .. M.COLLECTOR,
        "version=" .. tostring(S.version),
        "part=" .. tostring(S.part),
        "part_name=" .. tostring(S.partName),
        "previous_state_read=" .. tostring(S.previousRead),
        "seen_loaded=" .. tostring(S.seenLoaded) .. " seen_total=" .. tostring(S.seenTotal + #S.newSeen),
        "records=" .. tostring(S.records) .. " limit=" .. tostring(S.maxRecords) .. " limit_hits=" .. tostring(S.limitHits),
        "budget_ms=" .. tostring(S.budgetMs) .. " depth=" .. tostring(S.maxDepth) .. " nodes=" .. tostring(S.nodeCap)
            .. " flush_ms=" .. tostring(S.flushMs),
        "class=" .. tostring(S.className) .. " lang_hook=" .. tostring(S.langHook),
        "say_types=" .. (#typeNames > 0 and table.concat(typeNames, ",") or "-"),
        "errors=" .. tostring(S.errorCount or 0),
        "timer=" .. tostring(S.armed),
        "at=" .. stamp(),
        "# hook\tstatus\tcalls\tcjk\trecords\tdups\tin_shards\tlang\taborted\tmax_ms",
    }
    for _, name in ipairs(S.hookOrder) do
        local i = S.hooks[name]
        out[#out + 1] = table.concat({ name, i.status, i.calls, i.cjk, i.records, i.dups, i.inShards, i.lang,
            i.aborted, string.format("%.3f", i.maxMs) }, "\t")
    end
    return table.concat(out, "\n") .. "\n"
end

local function corpusName()
    if S.partSuffix == 0 then
        return "corpus-" .. S.partName .. ".jsonl"
    end
    return "corpus-" .. S.partName .. "-" .. tostring(S.partSuffix) .. ".jsonl"
end

function M.Flush()
    if #S.lines > 0 then
        writeFile(corpusName(), table.concat(S.lines))
    end
    if #S.newSeen > 0 and S.seenDirty ~= #S.newSeen then
        local body = S.seenText
        if body ~= "" and body:sub(-1) ~= "\n" then
            body = body .. "\n"
        end
        writeFile("seen.txt", body .. table.concat(S.newSeen, "\n") .. "\n")
        S.seenDirty = #S.newSeen
    end
    writeFile("server_text_state.txt", stateText())
    if S.bytes >= K.PART_CAP then
        S.partSuffix = S.partSuffix + 1
        S.lines, S.bytes = {}, 0
    end
    S.dirty = false
    S.lastFlush = nowMs()
end

function M.FlushMaybe(force)
    if not S.started or S.disabled then
        return
    end
    if not (S.dirty or force) then
        return
    end
    if force or nowMs() - S.lastFlush >= S.flushMs then
        local ok, err = pcall(M.Flush)
        if not ok then
            noteError("flush", err)
        end
    end
end

local function schedule(delay, step)
    local manager = nil
    pcall(function() manager = Game and Game.NewUIManager end)
    local addTimer = nil
    pcall(function() addTimer = manager and manager.AddTimerWithFunction end)
    if type(addTimer) ~= "function" then
        return false
    end
    local ok, result = pcall(addTimer, manager, delay, 1, function()
        local stepOk, err = pcall(step)
        if not stepOk then
            noteError("timer", err)
        end
    end)
    return ok and result ~= false
end

local function tick()
    if S.disabled then
        return
    end
    M.FlushMaybe(false)
    schedule(S.flushMs / 1000, tick)
end

local function arm()
    if S.armed or S.disabled then
        return
    end
    if schedule(S.flushMs / 1000, tick) then
        S.armed = true
        S.dirty = true
    end
end

-- Start ------------------------------------------------------------------------------------------

local function readFlags(df)
    S.budgetMs = math.max(0.1, tonumber(df.ServerTextBudgetMs) or 2)
    S.maxRecords = math.max(1, math.floor(tonumber(df.ServerTextMaxRecords) or 5000))
    S.flushMs = math.max(0, tonumber(df.ServerTextFlushSec) or 2) * 1000
end

local function loadSeen()
    S.seen, S.newSeen, S.seenTotal, S.seenText, S.seenDirty = {}, {}, 0, "", 0
    local text = readFile("seen.txt")
    S.seenLoaded = text ~= nil
    if text == nil then
        return
    end
    S.seenText = text
    for hash in text:gmatch("[%w]+") do
        if not S.seen[hash] then
            S.seen[hash] = true
            S.seenTotal = S.seenTotal + 1
        end
    end
end

local function register(loader)
    for _, method in ipairs(METHODS) do
        hookInfo(CLASS_SYMBOL .. "." .. method)
    end
    local okConst, errConst = pcall(loader.AfterLoad, CONST_MODULE, function(value, environment)
        pcall(captureConst, value, environment)
        return value
    end, K.OUTER_PRIORITY, "absru.server-text.const")
    if not okConst then
        noteError("register const", errConst)
    end
    local okReg, errReg = pcall(loader.AfterLoad, CLASS_MODULE, function(value, environment)
        local ok, err = pcall(installClass, value, environment)
        if not ok then
            noteError("install class", err)
        end
        return value
    end, K.PRIORITY, "absru.server-text.flowchart-action")
    if not okReg then
        noteError("register class", errReg)
    end
    S.langHook = "registered"
    local okLang, errLang = pcall(loader.AfterLoad, LANG_MODULE, function(value, environment)
        local manager = nil
        if type(value) == "table" and type(rawget(value, "TableDataManager")) == "table" then
            manager = value.TableDataManager
        elseif type(environment) == "table" and type(environment.TableDataManager) == "table" then
            manager = environment.TableDataManager
        elseif type(value) == "table" and type(value.GetLangStr) == "function" then
            manager = value
        end
        local ok, err = pcall(installLang, manager)
        if not ok then
            noteError("install GetLangStr", err)
        end
        return value
    end, K.OUTER_PRIORITY, "absru.server-text.lang")
    if not okLang then
        S.langHook = "register_failed: " .. tostring(errLang)
    end
end

function M.Start(loader, runtimeFixes, version)
    if S.started then
        return not S.disabled
    end
    local function off(reason)
        S.disabled, S.disabledReason = true, reason
        return false
    end
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.ServerTextCorpus then
        return off("flag")
    end
    if type(import) ~= "function" then
        return off("no import")
    end
    -- In game import() returns LuaFunctionLibrary as userdata: check only that the functions exist.
    local okLib, library = pcall(import, "LuaFunctionLibrary")
    if not okLib or library == nil then
        return off("import LuaFunctionLibrary failed: " .. tostring(library))
    end
    local okSave, save = pcall(function() return library.SaveStringContentToFile end)
    if not okSave or type(save) ~= "function" then
        return off("SaveStringContentToFile unavailable (library " .. type(library) .. ")")
    end
    local root = loader.Root
    if type(root) ~= "string" or root == "" then
        return off("no Loader.Root")
    end
    if type(loader.AfterLoad) ~= "function" then
        return off("no Loader.AfterLoad")
    end
    S.save = save
    S.libraryType = type(library)
    local okLoad, load = pcall(function() return library.LoadFile end)
    if okLoad and type(load) == "function" then
        S.load = load
    end
    S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/server_text/"
    S.version = tostring(version)
    S.rf = runtimeFixes
    readFlags(df)
    S.hooks, S.hookOrder, S.ours = {}, {}, setmetatable({}, { __mode = "k" })
    S.records, S.limitHits = 0, 0
    S.lines, S.bytes, S.partSuffix = {}, 0, 0
    S.lastFlush, S.dirty = 0, true
    S.className = "-"
    loadSeen()
    local previous = readFile("server_text_state.txt")
    S.previousRead = previous ~= nil
    local previousPart = previous and tonumber(previous:match("\npart=(%d+)")) or nil
    if previousPart ~= nil then
        S.part = previousPart + 1
        S.partName = string.format("%03d", S.part)
    else
        -- no readable state: the first session, or LoadFile does not work. The time in the name
        -- keeps every such session in its own file, so no earlier part is overwritten.
        S.part = 1
        S.partName = "001-" .. stamp("%Y%m%d-%H%M%S")
    end
    S.started = true
    register(loader)
    writeFile("server_text_load.txt", "[AbsruServerText] load " .. M.COLLECTOR .. " part=" .. S.partName
        .. " budget_ms=" .. S.budgetMs .. " max_records=" .. S.maxRecords .. " lang_hook=" .. tostring(S.langHook)
        .. " load_file=" .. tostring(S.load ~= nil) .. " previous_state_read=" .. tostring(S.previousRead)
        .. " seen_loaded=" .. tostring(S.seenLoaded) .. " seen=" .. tostring(S.seenTotal)
        .. " library=" .. tostring(S.libraryType) .. " dir=" .. S.dir .. " at=" .. stamp() .. "\n")
    pcall(arm)
    M.FlushMaybe(true)
    return true
end

-- Once any UI panel opens: a frame timer exists.
function M.OnPanelOpen()
    if not S.started or S.disabled then
        return
    end
    pcall(arm)
    pcall(installLangLate)
    M.FlushMaybe(false)
end

M.State = S
M.METHODS = METHODS
M.hashText = hashText
return M
