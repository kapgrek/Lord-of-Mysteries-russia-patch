-- AbsoluteRU display trap (TASK-061, stage 1b).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and DisplayTrap = true. Without the flag nothing is loaded,
-- nothing is wrapped and nothing is written.
--
-- Why: story lines like Chuck's bar replies reach the screen in Chinese, but the KSBC
-- dump (AbsruKsbcDump v2) found no such strings in any table Lua can see. This module
-- catches the Chinese text at the moment it is handed to a display method and writes
-- who handed it (hook, argument path, ids of the dialogue / cut-scene, Lua stack).
--
-- What it wraps (class methods, names taken from the game's bytecode, not guessed):
--   * display methods: GossipSystem bubbles, HeadInfoBubble.ShowCustomBubble,
--     HUDAside_Bubble.Refresh, Sequence_Panel, NPCSequence_Panel.OnRefresh,
--     SequencePanelInterface, SequenceTalk, DialogueV2 DialoguePanelInterface and
--     Dialogue_Panel (ShowContent / ShowOptions). Arguments are walked recursively
--     (depth <= DisplayTrapDepth, <= DisplayTrapNodes nodes); every string with CJK is
--     written. NPCSequence_Panel / SequenceTalk also have their text widgets read after
--     the call (path "view.<widget>");
--   * dialogue / cut-scene starts: DialogueManagerV2.PlayDialogue, NoCamera instances,
--     SceneDialogueTrigger, LocalClientVibeNpc, CinematicManager.StartPlayCinematic ->
--     display_trap_dialogs.txt; the last start is attached to every record as "ctx";
--   * Game.TableData.GetCutSceneDialogDataRow / GetDilaogueSeuqenceDataRow /
--     GetCutsceneDataRow: CJK in the returned row (helpers outside Init's row repair);
--   * HotfixUtils (PreHotfix, ApplyHotfixList, ..., PostHotfix): hotfix names, content
--     size, CJK snippets and marker hits -> display_trap_hotfix.txt; after PostHotfix the
--     applied / received hotfix name lists;
--   * Init.lua's talkcontent skip branch calls M.NoteTalkSkip: CJK that has no shard key
--     (typed letter by letter, so a growing text of one widget is one record).
--
-- Placement: display hooks register with priority 999000, below the data repair
-- (1000000), so the trap wraps the original and the repair wraps the trap: the trap sees
-- arguments after our translation ("layer":"inner"). If the repair was already installed
-- when the trap got there, the trap is outside it and walks the arguments after the call
-- (tables are repaired in place; "layer":"outer").
--
-- Limits: one record per (hook, text); DisplayTrapMaxRecords (2000) records per session;
-- files rewritten at most every DisplayTrapFlushSec (2 s); one hook call spends at most
-- DisplayTrapBudgetMs (1 ms) on walking, then the walk is dropped ("aborted" counter).
-- Everything runs in pcall; the original's results are returned unchanged.
--
-- Output (files only, LuaFunctionLibrary.SaveStringContentToFile) in
-- <Saved>/Mods/logs/display/:
--   display_trap-NNN.jsonl     records (new part each session, rolled at 512 KB)
--   display_trap_state.txt     counters per hook (installed / calls / cjk / records ...)
--   display_trap_dialogs.txt   dialogue / cut-scene / vibe-npc starts with ids
--   display_trap_hotfix.txt    server hotfix calls
--   display_trap_markers.txt   records that contain a marker (DisplayTrapMarkers)
--   display_trap_load.txt / display_trap_error.txt

local M = { TRAP = "v1" }
local S = {
    started = false, disabled = false, armed = false,
    budgetMs = 1, maxRecords = 2000, flushMs = 2000, maxDepth = 4, nodeCap = 200,
}

local CJK = "[\228-\233][\128-\191][\128-\191]"
local K = {
    TRAP_PRIORITY = 999000,     -- below the data repair (1000000): wrap the original first
    OUTER_PRIORITY = 3000000,   -- hotfix / TableData: outside everything else
    REPAIR_MARKER = "__cpddDataTextRepair_",
    MARKER = "__absruDisplayTrap",
    PART_CAP = 512 * 1024,
    STACK_CAP = 1600,
    TEXT_CAP = 2000,
    DIALOG_CAP = 600,
    TALK_HOOK = "Init.talkcontent_skip",
    TALK_SETTLE_MS = 1500,
    HOTFIX_NODES = 20000,
    HOTFIX_EVENTS = 200,
    HOTFIX_SNIPPETS = 40,
}

local ID_KEYS = {
    "DialogueID", "dialogueID", "DialogID", "dialogID", "dialogid", "AssetID", "assetID",
    "SeqAssetID", "CutsceneID", "cutID", "ID", "Id", "id", "uid", "eid", "Uid", "Eid",
    "entityId", "entityID", "InsID", "insID", "InstanceID", "instanceID", "TemplateID",
    "templateID", "templateId", "gossipID", "gossipId", "GossipID", "BubbleID", "bubbleId",
    "TalkerID", "talkerID", "NPCID", "QuestID", "loadID", "CinematicType", "DialogueType",
    "__cname",
}

-- { module, class symbol, methods, kind ("text" | "dialog"), options }
local SPECS = {
    { "Gameplay.LogicSystem.Gossip.GossipSystem", "GossipSystem",
        { "PlayBubbleByEidOrUid", "PlayBottomBubble", "PlayBubbleByTemplateId", "PlayBubbleByBubbleId",
          "ShowCustomBubbleByUid" }, "text" },
    { "Gameplay.LogicSystem.NewHeadInfo.HeadInfoUI.HeadInfoBubble", "HeadInfoBubble",
        { "ShowCustomBubble" }, "text" },
    { "Gameplay.LogicSystem.HUD.HUD_Aside.HUDAside_Bubble", "HUDAside_Bubble", { "Refresh" }, "text" },
    { "Gameplay.LogicSystem.NPC.Sequence.Sequence_Panel", "Sequence_Panel",
        { "ShowDialoguePanel", "OnSetBottomText", "SetBottomText", "ShowContent", "SetCacheShowDialogueData" },
        "text" },
    { "Gameplay.LogicSystem.NPC.Sequence.NPCSequence_Panel", "NPCSequence_Panel", { "OnRefresh" }, "text",
        { view = { "title_lua", "subtitle_lua", "small_lua" } } },
    { "Gameplay.LogicSystem.NPC.Sequence.SequencePanelInterface", "SequencePanelInterface",
        { "ShowDialoguePanel" }, "text" },
    { "Gameplay.LogicSystem.NPC.Sequence.SequenceTalk", "SequenceTalk", { "ShowContent", "ShowTalkWidget" }, "text",
        { view = { "Text_Name_lua", "Text_Title_lua", "RTB_TalkContent_lua", "RTB_TalkContent2_lua" } } },
    { "Gameplay.DialogueV2.DialoguePanelInterface", "DialoguePanelInterface", { "ShowContent", "ShowOptions" }, "text" },
    { "Gameplay.LogicSystem.NPC.Dialogue.Dialogue_Panel", "Dialogue_Panel", { "ShowContent", "ShowOptions" }, "text" },
    { "Gameplay.DialogueV2.DialogueManagerV2", "DialogueManagerV2", { "PlayDialogue", "activateNoCameraInstance" },
        "dialog" },
    { "Gameplay.DialogueV2.Instance.NoCameraDialogueInstance", "NoCameraDialogueInstance",
        { "Activate", "DealStateAndEventOnStart" }, "dialog" },
    { "Gameplay.DialogueV2.Instance.DialogueInstanceBase", "DialogueInstanceBase", { "Activate" }, "dialog" },
    { "Gameplay.NetEntities.SceneActor.SceneDialogueTrigger", "SceneDialogueTrigger",
        { "DelayPlayDialogue", "AfterEnterWorld" }, "dialog" },
    { "Gameplay.NetEntities.LocalEntity.LocalClientVibeNpc", "LocalClientVibeNpc", { "AfterEnterWorld" }, "dialog",
        { noCtx = true } },
    { "Gameplay.CinematicSystemV2.CinematicManager", "CinematicManager", { "StartPlayCinematic" }, "dialog" },
    { "Gameplay.CinematicSystem.CinematicManager", "CinematicManager", { "StartPlayCinematic" }, "dialog" },
}
local TABLE_HELPERS = { "GetCutSceneDialogDataRow", "GetDilaogueSeuqenceDataRow", "GetCutsceneDataRow" }
local HOTFIX_MODULE = "Framework.DoraSDK.HotfixUtils"
local HOTFIX_METHODS = { "PreHotfix", "ApplyHotfixList", "HandleRecvHotfix", "ExecuteHotfix", "doHotfix", "PostHotfix" }
local DEFAULT_MARKERS = { "连本带利", "普通的酒吧", "找人问问吧", "也不用担心酒钱", "魔术师" }

local clock = os.clock
local function nowMs()
    return clock() * 1000
end

local function stamp()
    local ok, value = pcall(os.date, "%Y-%m-%d %H:%M:%S")
    return ok and type(value) == "string" and value or tostring(nowMs())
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
    writeFile("display_trap_error.txt", "[AbsruDisplayTrap] errors=" .. tostring(S.errorCount) .. "\n"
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

local function scalarJson(value)
    local t = type(value)
    if t == "number" then
        return keyStr(value)
    elseif t == "boolean" then
        return tostring(value)
    end
    local text = tostring(value)
    if #text > 120 then
        text = text:sub(1, 120)
    end
    return jstr(text)
end

local function cut(text, cap)
    if #text <= cap then
        return text
    end
    -- do not split a UTF-8 sequence
    local n = cap
    while n > 0 and text:byte(n + 1) ~= nil and text:byte(n + 1) >= 128 and text:byte(n + 1) < 192 do
        n = n - 1
    end
    return text:sub(1, n) .. "...[" .. #text .. "b]"
end

-- Ids ----------------------------------------------------------------------------

local function idsFrom(source, prefix, out)
    if type(source) ~= "table" then
        return
    end
    for _, key in ipairs(ID_KEYS) do
        local value = rawget(source, key)
        local t = type(value)
        if t == "number" or (t == "string" and #value <= 120) or t == "boolean" then
            out[#out + 1] = jstr(prefix .. key) .. ":" .. scalarJson(value)
        end
    end
end

-- self ids, scalar arguments, ids of first-level table arguments
local function idsJson(packed)
    local out = {}
    idsFrom(packed[1], "self.", out)
    for i = 1, math.min(packed.n, 8) do
        local value = packed[i]
        local t = type(value)
        local name = "arg" .. tostring(i - 1)
        if t == "number" or t == "boolean" or (t == "string" and #value <= 120 and not value:find(CJK)) then
            out[#out + 1] = jstr(name) .. ":" .. scalarJson(value)
        elseif t == "table" and i > 1 then
            idsFrom(value, name .. ".", out)
        end
    end
    return "{" .. table.concat(out, ",") .. "}"
end

-- Shard lookup ---------------------------------------------------------------------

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

local function markerIn(text)
    for _, marker in ipairs(S.markers) do
        if text:find(marker, 1, true) then
            return marker
        end
    end
    return nil
end

local function traceback()
    if type(debug) ~= "table" or type(debug.traceback) ~= "function" then
        return ""
    end
    local ok, text = pcall(debug.traceback, "", 2)
    if not ok or type(text) ~= "string" then
        return ""
    end
    -- drop the trap's own frames (record / walk / observe / pcall) so the cap keeps the caller
    local keep = {}
    for line in text:gmatch("[^\n]+") do
        if not line:find("AbsruDisplayTrap", 1, true) and not line:find("in function 'pcall'", 1, true)
            and not line:find("^stack traceback") then
            keep[#keep + 1] = (line:gsub("^%s+", ""))
        end
    end
    return cut(table.concat(keep, "\n"), K.STACK_CAP)
end

-- Records --------------------------------------------------------------------------

local function hookInfo(name)
    local info = S.hooks[name]
    if info == nil then
        info = { status = "pending", layer = "-", calls = 0, cjk = 0, records = 0, dups = 0, aborted = 0,
            maxMs = 0, inShards = 0 }
        S.hooks[name] = info
        S.hookOrder[#S.hookOrder + 1] = name
    end
    return info
end

local function append(line)
    S.lines[#S.lines + 1] = line
    S.bytes = S.bytes + #line
    S.dirty = true
end

-- C: { hook, packed, stack, ids, ctx } -- stack / ids are taken once per hook call.
local function record(C, path, text)
    local info = hookInfo(C.hook)
    info.cjk = info.cjk + 1
    local key = C.hook .. "\0" .. text
    if S.seen[key] then
        info.dups = info.dups + 1
        return
    end
    if S.records >= S.maxRecords then
        S.limitHits = S.limitHits + 1
        return
    end
    S.seen[key] = true
    S.records = S.records + 1
    info.records = info.records + 1
    if C.stack == nil then
        C.stack = traceback()
    end
    if C.ids == nil then
        C.ids = C.packed and idsJson(C.packed) or "{}"
    end
    local inShards, translated = lookup(text)
    if inShards then
        info.inShards = info.inShards + 1
    end
    local marker = markerIn(text)
    local parts = {
        "{\"at\":", jstr(stamp()),
        ",\"hook\":", jstr(C.hook),
        ",\"layer\":", jstr(info.layer),
        ",\"path\":", jstr(path),
        ",\"s\":", jstr(cut(text, K.TEXT_CAP)),
        ",\"inShards\":", tostring(inShards == true),
    }
    if inShards then
        parts[#parts + 1] = ",\"tr\":" .. jstr(cut(translated, 400))
    end
    if marker then
        parts[#parts + 1] = ",\"marker\":" .. jstr(marker)
    end
    parts[#parts + 1] = ",\"ids\":" .. C.ids
    local ctx = C.ctx or S.ctx
    if ctx ~= nil then
        parts[#parts + 1] = ",\"ctx\":" .. ctx.json .. ",\"ctx_age_s\":"
            .. string.format("%.1f", (nowMs() - ctx.t) / 1000)
    end
    parts[#parts + 1] = ",\"stack\":" .. jstr(C.stack) .. "}\n"
    local line = table.concat(parts)
    append(line)
    if marker then
        S.markerLines[#S.markerLines + 1] = line
    end
end

-- Walk -------------------------------------------------------------------------------

local walk
local function walkUserdata(C, value, path, depth)
    local iterate = S.ksbcpairs
    if type(iterate) ~= "function" then
        return
    end
    local ok, err = pcall(function()
        local iter, state, init = iterate(value)
        local key, child = iter(state, init)
        while key ~= nil and not C.aborted do
            local childPath = path .. "." .. keyStr(key)
            walk(C, child, childPath, depth + 1)
            -- KSBC text fields: ksbcpairs gives the raw id, obj[key] the (i18n) text
            if type(child) == "number" then
                local okIdx, text = pcall(function() return value[key] end)
                if okIdx and type(text) == "string" and text:find(CJK) then
                    record(C, childPath .. "@idx", text)
                end
            end
            key, child = iter(state, key)
        end
    end)
    if not ok then
        C.iterErrors = (C.iterErrors or 0) + 1
    end
    return err
end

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
            record(C, path, value)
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
            if kt == "string" or kt == "table" or kt == "userdata" then
                walk(C, child, path .. "." .. keyStr(key), depth + 1)
            end
        end
    elseif t == "userdata" then
        if depth > S.maxDepth or C.visited[value] then
            return
        end
        C.visited[value] = true
        walkUserdata(C, value, path, depth)
    end
end

local function newContext(hook, packed)
    return { hook = hook, packed = packed, nodes = 0, visited = {}, aborted = false,
        deadline = nowMs() + S.budgetMs }
end

local function finishContext(C, started)
    local info = hookInfo(C.hook)
    local elapsed = nowMs() - started
    if elapsed > info.maxMs then
        info.maxMs = elapsed
    end
    if C.aborted then
        info.aborted = info.aborted + 1
    end
end

-- Dialogue starts ----------------------------------------------------------------------

local function noteDialog(hook, spec, packed)
    local ids = idsJson(packed)
    local opts = spec[5] or {}
    if not opts.noCtx then
        S.ctx = { json = "{\"hook\":" .. jstr(hook) .. ",\"ids\":" .. ids .. "}", t = nowMs() }
    end
    local key = hook .. "|" .. ids
    if S.dialogSeen[key] then
        return
    end
    S.dialogSeen[key] = true
    if #S.dialogs < K.DIALOG_CAP then
        S.dialogs[#S.dialogs + 1] = stamp() .. "\t" .. hook .. "\t" .. ids
        S.dirty = true
    end
end

-- View widgets read after the call (NPCSequence_Panel / SequenceTalk).
local function widgetText(widget)
    if widget == nil then
        return nil
    end
    local text = nil
    pcall(function()
        local value = widget:GetText()
        if type(value) == "string" then
            text = value
        elseif value ~= nil then
            local okStr, str = pcall(function() return value:ToString() end)
            text = okStr and type(str) == "string" and str or tostring(value)
        end
    end)
    return text
end

local function readView(C, names)
    local self = C.packed[1]
    local view = nil
    pcall(function() view = self.view end)
    if view == nil then
        return
    end
    for _, name in ipairs(names) do
        if C.aborted or nowMs() > C.deadline then
            C.aborted = true
            return
        end
        local widget = nil
        pcall(function() widget = view[name] end)
        local text = widgetText(widget)
        if type(text) == "string" and text:find(CJK) then
            record(C, "view." .. name, text)
        end
    end
end

-- Display hooks ---------------------------------------------------------------------------

-- phase "before" (arguments as they reach the original) or "after" (results returned)
local function observe(hook, spec, packed, phase)
    if S.disabled then
        return
    end
    local info = hookInfo(hook)
    local walkArgs = (phase == "before") == (info.layer ~= "outer")
    local opts = spec[5] or {}
    local view = phase == "after" and opts.view or nil
    if not walkArgs and view == nil then
        return
    end
    local started = nowMs()
    local C = newContext(hook, packed)
    if walkArgs then
        info.calls = info.calls + 1
        if spec[4] == "dialog" then
            noteDialog(hook, spec, packed)
        end
        local first = packed[1]
        if type(first) == "string" then
            walk(C, first, "arg0", 1)  -- called with a dot: there is no self
        end
        for i = 2, packed.n do
            if C.aborted then
                break
            end
            walk(C, packed[i], "arg" .. tostring(i - 1), 1)
        end
    end
    if view ~= nil and not C.aborted then
        readView(C, view)
    end
    finishContext(C, started)
    M.FlushMaybe(false)
end

local function observeSafe(hook, spec, packed, phase)
    local ok, err = pcall(observe, hook, spec, packed, phase)
    if not ok then
        noteError(hook, err)
    end
end

local function findClass(value, environment, spec)
    local symbol = spec[2]
    if type(value) == "table" and value[symbol] ~= nil then
        return value[symbol]
    end
    if type(environment) == "table" and environment[symbol] ~= nil then
        return environment[symbol]
    end
    local global = rawget(_G, symbol)
    if global ~= nil then
        return global
    end
    if type(value) == "table" then
        for _, method in ipairs(spec[3]) do
            if type(value[method]) == "function" then
                return value
            end
        end
    end
    return nil
end

local function installMethod(class, spec, method)
    local hook = spec[2] .. "." .. method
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
    local outer = class[K.REPAIR_MARKER .. tostring(S.version)] == true
    info.layer = outer and "outer" or "inner"
    local opts = spec[5] or {}
    local needAfter = outer or opts.view ~= nil
    local function tail(packed, ...)
        if needAfter then
            observeSafe(hook, spec, packed, "after")
        end
        return ...
    end
    local wrapper = function(...)
        local packed = pack(...)
        if not outer then
            observeSafe(hook, spec, packed, "before")
        end
        return tail(packed, original(...))
    end
    S.ours[wrapper] = true
    class[method] = wrapper
    done[method] = true
    info.status = "installed"
    S.dirty = true
end

local function installSpec(spec, value, environment)
    local class = findClass(value, environment, spec)
    if type(class) ~= "table" then
        for _, method in ipairs(spec[3]) do
            local info = hookInfo(spec[2] .. "." .. method)
            if info.status == "pending" then
                info.status = "no_class"
            end
        end
        return
    end
    for _, method in ipairs(spec[3]) do
        local ok, err = pcall(installMethod, class, spec, method)
        if not ok then
            hookInfo(spec[2] .. "." .. method).status = "error"
            noteError("install " .. spec[2] .. "." .. method, err)
        end
    end
end

-- TableData row helpers -------------------------------------------------------------------

local function installTableData(tableData)
    if type(tableData) ~= "table" then
        return
    end
    for _, name in ipairs(TABLE_HELPERS) do
        local hook = "TableData." .. name
        local info = hookInfo(hook)
        local current = tableData[name]
        if type(current) == "function" and not S.ours[current] then
            local original = current
            local function tail(packed, ...)
                local row = (...)
                local ok, err = pcall(function()
                    if S.disabled then
                        return
                    end
                    info.calls = info.calls + 1
                    local started = nowMs()
                    local C = newContext(hook, packed)
                    walk(C, row, "ret", 1)
                    finishContext(C, started)
                    M.FlushMaybe(false)
                end)
                if not ok then
                    noteError(hook, err)
                end
                return ...
            end
            local wrapper = function(...)
                return tail(pack(...), original(...))
            end
            S.ours[wrapper] = true
            tableData[name] = wrapper
            info.status = "installed"
            info.layer = "outer"
            S.dirty = true
        elseif current == nil and info.status == "pending" then
            info.status = "no_method"
        end
    end
end

-- Server hotfix ---------------------------------------------------------------------------

local function scanHotfixValue(event, value, path, depth, visited, budget)
    if budget.nodes <= 0 then
        event.truncated = true
        return
    end
    budget.nodes = budget.nodes - 1
    local t = type(value)
    if t == "string" then
        if #value <= 200 and not value:find("\n") then
            if #event.names < 200 then
                event.names[#event.names + 1] = path .. "=" .. value
            end
            return
        end
        local cjk, snippets = 0, event.snippets
        for line in value:gmatch("[^\n]+") do
            if line:find(CJK) then
                cjk = cjk + 1
                if #snippets < K.HOTFIX_SNIPPETS then
                    snippets[#snippets + 1] = path .. ": " .. cut(line, 200)
                end
            end
        end
        local marker = markerIn(value)
        event.contents[#event.contents + 1] = path .. " len=" .. #value .. " cjk_lines=" .. cjk
            .. (marker and (" MARKER=" .. marker) or "")
        if marker then
            event.marker = marker
        end
    elseif t == "table" then
        if depth > 6 or visited[value] then
            return
        end
        visited[value] = true
        for key, child in next, value do
            scanHotfixValue(event, child, path .. "." .. keyStr(key), depth + 1, visited, budget)
        end
    elseif t == "number" or t == "boolean" then
        if #event.names < 200 then
            event.names[#event.names + 1] = path .. "=" .. tostring(value)
        end
    end
end

local function writeHotfix()
    local out = { "[AbsruDisplayTrap] hotfix events=" .. #S.hotfix .. " hook=" .. tostring(S.hotfixHook) }
    for _, event in ipairs(S.hotfix) do
        out[#out + 1] = "== " .. event.at .. " " .. event.method .. (event.marker and (" MARKER=" .. event.marker) or "")
            .. (event.truncated and " (truncated)" or "")
        for _, line in ipairs(event.names) do out[#out + 1] = "  name " .. line end
        for _, line in ipairs(event.contents) do out[#out + 1] = "  content " .. line end
        for _, line in ipairs(event.snippets) do out[#out + 1] = "  cjk " .. line end
    end
    writeFile("display_trap_hotfix.txt", table.concat(out, "\n") .. "\n")
end

local function noteHotfix(method, packed)
    if #S.hotfix >= K.HOTFIX_EVENTS then
        return
    end
    local event = { at = stamp(), method = method, names = {}, contents = {}, snippets = {} }
    local budget = { nodes = K.HOTFIX_NODES }
    local visited = {}
    for i = 1, packed.n do
        scanHotfixValue(event, packed[i], "arg" .. tostring(i - 1), 1, visited, budget)
    end
    S.hotfix[#S.hotfix + 1] = event
    writeHotfix()
end

-- After PostHotfix: what the game itself reports as applied / received.
local function noteHotfixLists(utils)
    for _, getter in ipairs({ "GetAppliedHotfixList", "GetRecvHotfixNameList" }) do
        local fn = utils[getter]
        if type(fn) == "function" then
            local ok, result = pcall(fn)
            if not ok or result == nil then
                ok, result = pcall(fn, utils)
            end
            noteHotfix(getter .. (ok and "" or " (failed: " .. tostring(result) .. ")"), pack(ok and result or nil))
        end
    end
end

local function installHotfix(value, environment)
    local utils = type(value) == "table" and value.HotfixUtils or nil
    if type(utils) ~= "table" and type(environment) == "table" then
        utils = environment.HotfixUtils
    end
    if type(utils) ~= "table" and type(value) == "table" and type(value.PostHotfix) == "function" then
        utils = value
    end
    if type(utils) ~= "table" then
        pcall(function() utils = Game and Game.HotfixUtils end)
    end
    if type(utils) ~= "table" then
        S.hotfixHook = "no_utils"
        return
    end
    local done = rawget(utils, K.MARKER)
    if type(done) ~= "table" then
        done = {}
        rawset(utils, K.MARKER, done)
    end
    local wrapped = {}
    for _, method in ipairs(HOTFIX_METHODS) do
        local original = utils[method]
        if type(original) == "function" and not done[method] and not S.ours[original] then
            local function tail(...)
                if method == "PostHotfix" then
                    local ok, err = pcall(noteHotfixLists, utils)
                    if not ok then
                        noteError("hotfix lists", err)
                    end
                end
                return ...
            end
            local wrapper = function(...)
                local ok, err = pcall(noteHotfix, method, pack(...))
                if not ok then
                    noteError("hotfix " .. method, err)
                end
                return tail(original(...))
            end
            S.ours[wrapper] = true
            utils[method] = wrapper
            done[method] = true
            wrapped[#wrapped + 1] = method
        end
    end
    S.hotfixHook = "installed:" .. table.concat(wrapped, ",")
    S.dirty = true
end

-- talkcontent skip branch (Init.lua) ----------------------------------------------------------

local function commitTalk(path, pending)
    local info = hookInfo(K.TALK_HOOK)
    local inShards = lookup(pending.text)
    if inShards then
        info.inShards = info.inShards + 1
        return
    end
    record({ hook = K.TALK_HOOK, stack = pending.stack, ids = "{}", ctx = pending.ctx }, path, pending.text)
end

local function noteTalk(widget, text)
    local info = hookInfo(K.TALK_HOOK)
    info.status, info.layer = "installed", "init"
    info.calls = info.calls + 1
    local path = "?"
    pcall(function() path = tostring(widget:GetPathName()) end)
    local pending = S.pendingTalk[path]
    if pending ~= nil then
        if text:sub(1, #pending.text) == pending.text then
            pending.text, pending.t = text, nowMs()  -- the same line, typed further
            return
        end
        S.pendingTalk[path] = nil
        commitTalk(path, pending)
    end
    S.pendingTalk[path] = { text = text, t = nowMs(), stack = traceback(), ctx = S.ctx }
end

function M.NoteTalkSkip(widget, text)
    if not S.started or S.disabled or type(text) ~= "string" or not text:find(CJK) then
        return
    end
    local ok, err = pcall(noteTalk, widget, text)
    if not ok then
        noteError("talkcontent", err)
    end
    M.FlushMaybe(false)
end

-- Flush ------------------------------------------------------------------------------------------

local function stateText()
    local out = {
        "[AbsruDisplayTrap] " .. M.TRAP,
        "version=" .. tostring(S.version),
        "part=" .. tostring(S.part),
        "records=" .. tostring(S.records) .. " limit=" .. tostring(S.maxRecords) .. " limit_hits=" .. tostring(S.limitHits),
        "budget_ms=" .. tostring(S.budgetMs) .. " depth=" .. tostring(S.maxDepth) .. " nodes=" .. tostring(S.nodeCap)
            .. " flush_ms=" .. tostring(S.flushMs),
        "dialogs=" .. #S.dialogs .. " hotfix_events=" .. #S.hotfix .. " hotfix_hook=" .. tostring(S.hotfixHook),
        "markers_hit=" .. #S.markerLines,
        "errors=" .. tostring(S.errorCount or 0),
        "timer=" .. tostring(S.armed),
        "ctx=" .. (S.ctx and S.ctx.json or "-"),
        "at=" .. stamp(),
        "# hook\tstatus\tlayer\tcalls\tcjk\trecords\tdups\tin_shards\taborted\tmax_ms",
    }
    for _, name in ipairs(S.hookOrder) do
        local i = S.hooks[name]
        out[#out + 1] = table.concat({ name, i.status, i.layer, i.calls, i.cjk, i.records, i.dups, i.inShards,
            i.aborted, string.format("%.3f", i.maxMs) }, "\t")
    end
    return table.concat(out, "\n") .. "\n"
end

function M.Flush()
    local now = nowMs()
    for path, pending in pairs(S.pendingTalk) do
        if now - pending.t >= K.TALK_SETTLE_MS then
            S.pendingTalk[path] = nil
            commitTalk(path, pending)
        end
    end
    if #S.lines > 0 then
        writeFile(string.format("display_trap-%03d.jsonl", S.part), table.concat(S.lines))
    end
    if #S.markerLines > 0 then
        writeFile("display_trap_markers.txt", table.concat(S.markerLines))
    end
    writeFile("display_trap_dialogs.txt", "# at\thook\tids\n" .. table.concat(S.dialogs, "\n") .. "\n")
    writeFile("display_trap_state.txt", stateText())
    if S.bytes >= K.PART_CAP then
        S.part = S.part + 1
        S.lines, S.bytes = {}, 0
    end
    S.dirty = false
    S.lastFlush = now
end

function M.FlushMaybe(force)
    if not S.started or S.disabled then
        return
    end
    local pendingTalk = next(S.pendingTalk) ~= nil
    if not (S.dirty or pendingTalk or force) then
        return
    end
    if force or nowMs() - S.lastFlush >= S.flushMs then
        local ok, err = pcall(M.Flush)
        if not ok then
            noteError("flush", err)
        end
    end
end

-- Timer: flushes the tail (settled talkcontent lines, counters) when no hook fires.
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
    S.budgetMs = math.max(0.1, tonumber(df.DisplayTrapBudgetMs) or 1)
    S.maxRecords = math.max(1, math.floor(tonumber(df.DisplayTrapMaxRecords) or 2000))
    S.flushMs = math.max(0, tonumber(df.DisplayTrapFlushSec) or 2) * 1000
    S.maxDepth = math.max(1, math.floor(tonumber(df.DisplayTrapDepth) or 4))
    S.nodeCap = math.max(1, math.floor(tonumber(df.DisplayTrapNodes) or 200))
    S.markers = {}
    for _, marker in ipairs(type(df.DisplayTrapMarkers) == "table" and df.DisplayTrapMarkers or DEFAULT_MARKERS) do
        if type(marker) == "string" and marker ~= "" then
            S.markers[#S.markers + 1] = marker
        end
    end
end

local function register(loader)
    for _, spec in ipairs(SPECS) do
        for _, method in ipairs(spec[3]) do
            hookInfo(spec[2] .. "." .. method)
        end
        local okReg, errReg = pcall(loader.AfterLoad, spec[1], function(value, environment)
            local ok, err = pcall(installSpec, spec, value, environment)
            if not ok then
                noteError("install " .. spec[1], err)
            end
            return value
        end, K.TRAP_PRIORITY, "absru.display-trap." .. spec[1]:gsub("[^%w]", "-"))
        if not okReg then
            noteError("register " .. spec[1], errReg)
        end
    end
    for _, name in ipairs(TABLE_HELPERS) do
        hookInfo("TableData." .. name)
    end
    pcall(loader.AfterLoad, "Data.Excel.TableData", function(value, environment)
        local tableData = nil
        if type(value) == "table" and type(value.GetCutSceneDialogDataRow) == "function" then
            tableData = value
        elseif type(value) == "table" and type(value.TableData) == "table" then
            tableData = value.TableData
        elseif type(environment) == "table" and type(environment.TableData) == "table" then
            tableData = environment.TableData
        end
        pcall(installTableData, tableData)
        pcall(function() installTableData(Game and Game.TableData) end)
        return value
    end, K.OUTER_PRIORITY, "absru.display-trap.table-data")
    S.hotfixHook = "registered"
    local okHot, errHot = pcall(loader.AfterLoad, HOTFIX_MODULE, function(value, environment)
        local ok, err = pcall(installHotfix, value, environment)
        if not ok then
            noteError("install hotfix", err)
        end
        return value
    end, K.OUTER_PRIORITY, "absru.display-trap.hotfix")
    if not okHot then
        S.hotfixHook = "register_failed: " .. tostring(errHot)
    end
end

function M.Start(loader, runtimeFixes, version)
    if S.started then
        return not S.disabled
    end
    -- Every early exit leaves S.disabledReason: Init.lua puts it into display_trap_load_init.txt.
    local function off(reason)
        S.disabled, S.disabledReason = true, reason
        return false
    end
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.DisplayTrap then
        return off("flag")
    end
    if type(import) ~= "function" then
        return off("no import")
    end
    -- In game import() returns LuaFunctionLibrary as userdata, not a table (first run 05.12):
    -- check only that the functions exist, like AbsruDiagnostics and AbsruKsbcDump do.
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
    S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/display/"
    S.version = tostring(version)
    S.rf = runtimeFixes
    S.ksbcpairs = rawget(_G, "ksbcpairs")
    readFlags(df)
    S.hooks, S.hookOrder, S.ours = {}, {}, setmetatable({}, { __mode = "k" })
    S.seen, S.records, S.limitHits = {}, 0, 0
    S.lines, S.bytes, S.markerLines = {}, 0, {}
    S.dialogs, S.dialogSeen, S.hotfix = {}, {}, {}
    S.pendingTalk, S.lastFlush, S.dirty = {}, 0, true
    local previous = readFile("display_trap_state.txt")
    S.part = ((previous and tonumber(previous:match("part=(%d+)"))) or 0) + 1
    S.started = true
    hookInfo(K.TALK_HOOK).status = "waiting_init"
    register(loader)
    writeFile("display_trap_load.txt", "[AbsruDisplayTrap] load " .. M.TRAP .. " part=" .. S.part
        .. " budget_ms=" .. S.budgetMs .. " max_records=" .. S.maxRecords .. " hotfix_hook=" .. tostring(S.hotfixHook)
        .. " ksbcpairs=" .. tostring(S.ksbcpairs ~= nil) .. " load_file=" .. tostring(S.load ~= nil)
        .. " library=" .. tostring(S.libraryType) .. " dir=" .. S.dir .. " at=" .. stamp() .. "\n")
    pcall(arm)
    M.FlushMaybe(true)
    return true
end

-- Once any UI panel opens: a frame timer exists, Game.TableData is live.
function M.OnPanelOpen()
    if not S.started or S.disabled then
        return
    end
    if S.ksbcpairs == nil then
        S.ksbcpairs = rawget(_G, "ksbcpairs")
    end
    pcall(arm)
    pcall(function() installTableData(Game and Game.TableData) end)
    M.FlushMaybe(false)
end

M.State = S
M.SPECS = SPECS
return M
