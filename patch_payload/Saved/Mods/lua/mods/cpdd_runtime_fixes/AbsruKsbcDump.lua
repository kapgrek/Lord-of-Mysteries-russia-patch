-- AbsoluteRU KSBC text dumper (TASK-061).
--
-- Dev-only. Init.lua loads this module only when Saved/Mods/lua/absoluteru_dev.lua
-- returns Enabled = true and KsbcTextDump = true. Without the flag nothing is loaded and
-- nothing runs.
--
-- Why: story text of cut-scenes and part of the dialogues lives in the game's KSBC data
-- (Data/Excel/ksbc/TableData.ksbc, NetEase format, decoded only by the native ksbc_load),
-- not in StringDB. TASK-060 audited StringDB only, so these lines were never extracted.
-- This module reads the already-decoded data inside the running game and writes every
-- string value that contains CJK to files; tools/KsbcTextAudit.ps1 compares them with
-- the translation batches.
--
-- What it walks:
--   * every table of Game.KsbcMgr.entry. The list comes from enumerating entry itself
--     (ksbcpairs/pairs) when that works, otherwise from AbsruKsbcTables.lua (the 1346
--     Data/Excel/Annotation/Anno_*.luac names). ksbc_probe.txt says which one was used.
--     An ordinary table is { data = { [id] = row } }; its rows under "data" are walked (v2);
--   * entry.KSBC_Dialogue (all DialogueV2 assets, as DialogueLoader.LoadKSBCAsset reads
--     them), walked deeper than ordinary tables, last;
--   * additionally, every dialogue asset the game loads while the flag is on
--     (DialogueLoader.Load / LoadKSBCAsset / LoadLuaAsset wrappers) ->
--     ksbc_dialogue_loaded-NNN.jsonl, every call listed in ksbc_dialogue_state.txt;
--   * v2: ksbc_rows.txt, a typed dump of a few rows of the story tables (CutSceneDialogData,
--     DialogueTalkData, ...), the same rows via TableDataManager:GetRow / Game.TableData,
--     and dialogue assets KsbcProbeIds (default 10038034) -- to see how story text is stored.
--   * v2: scalars of KSBC userdata are also read as obj[key] (accessor); differing CJK text
--     is written with the field path suffixed "@idx". Invalidated userdata is re-resolved.
-- Rows and fields are iterated with the game's own helper ksbcpairs (Framework/Ksbc/
-- KsbcReader) for KSBC userdata and with next for plain Lua tables. Only reads, no writes
-- into game data.
--
-- Budget: one walker with an explicit stack, resumable at any node, runs from the frame
-- timer (Game.NewUIManager:AddTimerWithFunction) for at most KsbcBudgetMs (default 2 ms)
-- per tick. Nothing walks all tables in one frame (LESSONS, TASK-005).
--
-- Output: files only, via LuaFunctionLibrary.SaveStringContentToFile, in
-- <Saved>/Mods/logs/ksbc/ (C7.log is not up at Init load time, TASK-007):
--   ksbc_text-NNN.jsonl   one record per line: {"t":table,"r":row,"f":field path,"s":text};
--                         unique texts per table (a resumed table may repeat a few lines)
--   ksbc_progress.txt     resume cursor (table, rows done, part); status=done stops reruns
--   ksbc_tables.tsv       one line per finished table: name, kind, rows, cjk unique, status
--   ksbc_done.txt         summary when every table is walked
--   ksbc_probe.txt        what the game exposes (entry enumeration, helpers, samples)
--   ksbc_error.txt        any error caught by pcall (the game keeps running)
--   ksbc_load.txt / ksbc_start.txt  load and arming outcome
--   ksbc_dialogue_loaded-NNN.jsonl  dialogue assets loaded during play (t="dialogue_loaded")
--
-- Flags (absoluteru_dev.lua): KsbcTextDump = true (required); KsbcBudgetMs (default 2);
-- KsbcDelaySec (default 20, wait after entering the world); KsbcMaxDepth (default 6, for
-- tables); KsbcDialogueDepth (default 16); KsbcPartKB (default 1024);
-- KsbcTextDumpRestart = true (start over even if ksbc_progress.txt says done);
-- KsbcProbeIds = { ... } (row / dialogue ids for ksbc_rows.txt, default { 10038034 }).

local M = { DUMPER = "v2" }
local S = {
    started = false, disabled = false, armed = false, setupDone = false, done = false,
    budgetMs = 2, delaySec = 20, maxDepth = 6, dialogueDepth = 16, partCap = 1024 * 1024,
    nodesPerTick = nil,  -- test hook (mock run): hard cap of walker steps per tick
}

local CJK = "[\228-\233][\128-\191][\128-\191]"
local DIALOGUE_TABLE = "KSBC_Dialogue"
local DIALOGUE_LOADER_MODULE = "Gameplay.DialogueV2.DialogueLoader"
local POLL_SEC = 5            -- poll period while waiting for the world / KsbcMgr.entry
local FLUSH_MS = 5000         -- min wall time between part/progress rewrites
local CHECK_EVERY = 64        -- walker steps between clock checks
local ROW_NODE_CAP = 200000   -- per row of an ordinary table (pathological data guard)
local DIALOGUE_NODE_CAP = 500000
local LOADED_NODE_CAP = 100000
local SAMPLE_KEYS = 12

local clock = os.clock
local function nowMs()
    return clock() * 1000
end

local function stamp()
    local ok, value = pcall(os.date, "%Y-%m-%d %H:%M:%S")
    return ok and type(value) == "string" and value or tostring(nowMs())
end

local function importSafe(name)
    if type(import) ~= "function" then
        return nil
    end
    local ok, result = pcall(import, name)
    return ok and result or nil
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
    if ok and type(result) == "string" and result ~= "" then
        return result
    end
    return nil
end

local function parseKv(text)
    local out = {}
    if type(text) == "string" then
        for key, value in text:gmatch("([%w_]+)=([^\r\n]*)") do
            out[key] = value
        end
    end
    return out
end

S.errors = {}
local function noteError(where, err)
    S.errorCount = (S.errorCount or 0) + 1
    if #S.errors < 50 then
        S.errors[#S.errors + 1] = tostring(where) .. ": " .. tostring(err)
    end
    writeFile("ksbc_error.txt", "[AbsruKsbcDump] errors=" .. tostring(S.errorCount) .. "\n"
        .. table.concat(S.errors, "\n") .. "\n")
end

local function fatal(where, err)
    S.disabled = true
    noteError(where, err)
end

-- JSON -------------------------------------------------------------------------

-- Byte-keyed (34 = quote, 92 = backslash) so VerifyPatch's quote heuristic stays balanced.
local ESC = { [34] = "\\\"", [92] = "\\\\", [10] = "\\n", [13] = "\\r", [9] = "\\t" }
local function jstr(text)
    return "\"" .. text:gsub("[%c\"\\]", function(c)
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

-- Iteration over Lua tables and KSBC userdata ----------------------------------

local function isSpecial(value)
    local manager = nil
    pcall(function() manager = Game and Game.TableDataManager end)
    local check = manager and manager.isSpecialUEType
    if type(check) ~= "function" then
        return false
    end
    local ok, special = pcall(check, manager, value)
    return ok and special == true
end

-- Returns f, s, k0 of a generic-for iterator, or nil when the value cannot be iterated.
local function openIter(value)
    local kind = type(value)
    if kind == "table" then
        return next, value, nil
    end
    if kind == "userdata" then
        local iterate = S.ksbcpairs or rawget(_G, "ksbcpairs")
        if type(iterate) ~= "function" or isSpecial(value) then
            return nil
        end
        local ok, f, s, k0 = pcall(iterate, value)
        if ok and type(f) == "function" then
            return f, s, k0
        end
    end
    return nil
end

local function getEntry()
    local entry = nil
    pcall(function() entry = Game and Game.KsbcMgr and Game.KsbcMgr.entry end)
    return entry
end

local function index(owner, key)
    local ok, value = pcall(function() return owner[key] end)
    if ok then
        return value
    end
    return nil
end

-- Walker -----------------------------------------------------------------------
-- A job walks one container. stack[1] (depth 0) iterates its rows; a row frame has
-- depth 1, its fields depth 2, ... A frame is { f, s, k, path, depth, obj, ud, keys }:
-- obj is the container being iterated, keys the key path from the job root to obj.
--
-- v2 (after the first in-game run):
--   * index read: ksbcpairs may hand out raw values, while obj[key] goes through the KSBC
--     accessor (i18n callback). For every scalar of a userdata container that is not
--     already a CJK string, obj[key] is read too; a CJK string that differs from the raw
--     value is written with the field path suffixed "@idx".
--   * recovery: KSBC userdata can be invalidated between frames (KsbcMgr cache rotation;
--     the first run lost KSBC_SpaceData with "call next with invalid userdata"). On that
--     error the container is re-resolved from the job root by its key path and iteration
--     continues after the last key (at most 3 times per frame).

local function newJob(name, container, maxDepth, nodeCap, sink, resolve)
    local f, s, k0 = openIter(container)
    if not f then
        return nil
    end
    return {
        name = name, maxDepth = maxDepth, nodeCap = nodeCap, sink = sink, resolve = resolve,
        stack = { { f = f, s = s, k = k0, path = "", depth = 0, obj = container,
            ud = type(container) == "userdata", keys = {} } },
        rowsDone = 0, skip = 0, rowKey = "", rowNodes = 0, seen = {},
        unique = 0, cjkAll = 0, iterErrors = 0, truncated = 0, recovered = 0, idxHits = 0,
    }
end

local function sameKey(a, b)
    return a == b or (a ~= nil and b ~= nil and keyStr(a) == keyStr(b))
end

local RECOVER_SCAN_MAX = 2000000
local function recoverFrame(J, frame)
    frame.retries = (frame.retries or 0) + 1
    if frame.retries > 3 or type(J.resolve) ~= "function" then
        return false
    end
    local obj = J.resolve()
    for _, key in ipairs(frame.keys) do
        if obj == nil then
            return false
        end
        obj = index(obj, key)
    end
    local f, s, k0 = openIter(obj)
    if not f then
        return false
    end
    local k = k0
    if frame.k ~= nil then
        local found, n = false, 0
        while n < RECOVER_SCAN_MAX do
            local ok, key = pcall(f, s, k)
            if not ok or key == nil then
                break
            end
            k, n = key, n + 1
            if sameKey(key, frame.k) then
                found = true
                break
            end
        end
        if not found then
            return false
        end
    end
    frame.f, frame.s, frame.k, frame.obj = f, s, k, obj
    J.recovered = J.recovered + 1
    return true
end

local function childKeys(keys, key)
    local out = {}
    for i = 1, #keys do
        out[i] = keys[i]
    end
    out[#out + 1] = key
    return out
end

local function popFrame(J)
    local frame = table.remove(J.stack)
    if frame and frame.depth == 1 then
        J.rowsDone = J.rowsDone + 1
    end
end

local function emit(J, path, text)
    J.cjkAll = J.cjkAll + 1
    if J.seen[text] then
        return
    end
    J.seen[text] = true
    J.unique = J.unique + 1
    J.sink('{"t":' .. jstr(J.name) .. ',"r":' .. jstr(J.rowKey) .. ',"f":' .. jstr(path)
        .. ',"s":' .. jstr(text) .. '}\n')
end

-- Walks until the job is finished ("done") or the deadline / step cap is reached ("yield").
local function stepJob(J, deadline, stepCap)
    local stack = J.stack
    local steps = 0
    while true do
        local n = #stack
        if n == 0 then
            return "done"
        end
        steps = steps + 1
        if steps % CHECK_EVERY == 0 and nowMs() >= deadline then
            return "yield"
        end
        if stepCap and steps > stepCap then
            return "yield"
        end
        local frame = stack[n]
        local ok, key, value = pcall(frame.f, frame.s, frame.k)
        if not ok then
            J.iterErrors = J.iterErrors + 1
            J.lastIterError = tostring(key)
            if not (tostring(key):find("invalid userdata", 1, true) and recoverFrame(J, frame)) then
                popFrame(J)
            end
        elseif key == nil then
            popFrame(J)
        else
            frame.k = key
            local depth = frame.depth
            local walk = true
            if depth == 0 then
                if J.skip > 0 then
                    -- resume: rows walked by an earlier session
                    J.skip = J.skip - 1
                    J.rowsDone = J.rowsDone + 1
                    walk = false
                else
                    J.rowKey = keyStr(key)
                    J.rowNodes = 0
                end
            end
            if walk then
                J.rowNodes = J.rowNodes + 1
                local path = ""
                if depth > 0 then
                    path = frame.path == "" and keyStr(key) or (frame.path .. "." .. keyStr(key))
                end
                local kind = type(value)
                local pushed = false
                local isCjk = kind == "string" and value:find(CJK) ~= nil
                if isCjk then
                    emit(J, path, value)
                elseif (kind == "table" or kind == "userdata") and depth + 1 <= J.maxDepth then
                    local f, s, k0 = openIter(value)
                    if f then
                        stack[#stack + 1] = { f = f, s = s, k = k0, path = path, depth = depth + 1,
                            obj = value, ud = kind == "userdata", keys = childKeys(frame.keys, key) }
                        pushed = true
                    end
                end
                if not isCjk and frame.ud and kind ~= "table" and kind ~= "userdata" then
                    -- index read through the KSBC accessor (see the walker header)
                    local alt = index(frame.obj, key)
                    if type(alt) == "string" and alt ~= value and alt:find(CJK) then
                        J.idxHits = J.idxHits + 1
                        emit(J, path .. "@idx", alt)
                    end
                end
                if depth == 0 and not pushed then
                    J.rowsDone = J.rowsDone + 1
                end
                if J.rowNodes > J.nodeCap and #stack > 1 then
                    J.truncated = J.truncated + 1
                    while #stack > 1 do
                        popFrame(J)
                    end
                end
            end
        end
    end
end

-- Part file ------------------------------------------------------------------------

local function partName(n)
    return string.format("ksbc_text-%03d.jsonl", n)
end

local function mainSink(line)
    local lines = S.partLines
    lines[#lines + 1] = line
    S.partBytes = S.partBytes + #line
    S.records = S.records + 1
    if S.partBytes >= S.partCap then
        S.flush(true)
    end
end

local function writeTables()
    writeFile("ksbc_tables.tsv", "table\tkind\trows\tcjk_unique\tcjk_all\tstatus\tnote\n"
        .. table.concat(S.tableLines))
end

local function writeProgress(status)
    local J = S.job
    writeFile("ksbc_progress.txt", table.concat({
        "status=" .. tostring(status),
        "dumper=" .. M.DUMPER,
        "list=" .. tostring(S.listMethod),
        "tables_total=" .. tostring(S.tables and #S.tables or 0),
        "table_index=" .. tostring(S.ti or 0),
        "table=" .. tostring(S.tables and S.tables[S.ti or 0] or ""),
        "rows_done=" .. tostring(J and J.rowsDone or 0),
        "part=" .. tostring(S.partNo),
        "records=" .. tostring(S.records),
        "sessions=" .. tostring(S.sessions),
        "version=" .. tostring(S.version),
        "at=" .. stamp(),
        "",
    }, "\n"))
end

function S.flush(roll)
    if #S.partLines > 0 then
        writeFile(partName(S.partNo), table.concat(S.partLines))
    end
    writeProgress(S.done and "done" or "running")
    writeTables()
    S.lastFlushMs = nowMs()
    if roll and #S.partLines > 0 then
        S.partNo = S.partNo + 1
        S.partLines = {}
        S.partBytes = 0
        S.parts = S.parts + 1
    end
end

-- Probe + table list ---------------------------------------------------------------

local function countKeys(iterate, value)
    local ok, f, s, k0 = pcall(iterate, value)
    if not ok or type(f) ~= "function" then
        return false, 0, {}, { tostring(f) }
    end
    local count, names, sample = 0, {}, {}
    local okLoop, err = pcall(function()
        local k = k0
        while true do
            local key = f(s, k)
            if key == nil then
                break
            end
            k = key
            count = count + 1
            if type(key) == "string" then
                names[#names + 1] = key
            end
            if #sample < SAMPLE_KEYS then
                sample[#sample + 1] = keyStr(key)
            end
            if count > 100000 then
                break
            end
        end
    end)
    return okLoop, count, names, okLoop and sample or { tostring(err) }
end

-- First `limit` raw keys of a table / KSBC userdata.
local function rawKeys(value, limit)
    local list = {}
    local f, s, k0 = openIter(value)
    if f then
        pcall(function()
            local k = k0
            while #list < limit do
                local key = f(s, k)
                if key == nil then
                    break
                end
                k = key
                list[#list + 1] = key
            end
        end)
    end
    return list
end

-- Same, as strings.
local function sampleKeys(value, limit)
    local list = rawKeys(value, limit)
    for i = 1, #list do
        list[i] = keyStr(list[i])
    end
    return list
end

-- Typed row probe (v2) -> ksbc_rows.txt ----------------------------------------------
-- The first run found no CJK at all in CutSceneDialogData / BubbleData / GossipData /
-- NoCameraDialogueGossipData and no trace of NoCamera dialogue 10038034. This writes every
-- field of a few rows with its type and value, the obj[key] accessor value when it differs,
-- and the same rows read through TableDataManager:GetRow and Game.TableData helpers.

local PROBE_TABLES = {
    "CutSceneDialogData", "DialogueTalkData", "NoCameraDialogueGossipData", "GossipData",
    "BubbleData", "CutSceneFullScreenTextData", "DialogueBlackScreenText", "DialogueOptionText",
    "TalkData",
}
local PROBE_LINES_MAX = 30000

local function valueText(value)
    local kind = type(value)
    if kind == "string" then
        return jstr(value:sub(1, 200))
    end
    if kind == "number" or kind == "boolean" or kind == "nil" then
        return tostring(value)
    end
    return kind
end

local function typedDump(obj, path, depth, maxDepth, out, cap)
    local f, s, k0 = openIter(obj)
    if not f then
        return
    end
    local isUd = type(obj) == "userdata"
    local ok, err = pcall(function()
        local k = k0
        while #out < cap do
            local key, value = f(s, k)
            if key == nil then
                break
            end
            k = key
            local p = path == "" and keyStr(key) or (path .. "." .. keyStr(key))
            local kind = type(value)
            if kind == "table" or kind == "userdata" then
                out[#out + 1] = p .. " = " .. kind
                if depth < maxDepth then
                    typedDump(value, p, depth + 1, maxDepth, out, cap)
                end
            else
                local line = p .. " = " .. kind .. ":" .. valueText(value)
                if isUd then
                    local alt = index(obj, key)
                    if alt ~= value then
                        line = line .. "  [idx " .. type(alt) .. ":" .. valueText(alt) .. "]"
                    end
                end
                out[#out + 1] = line
            end
        end
    end)
    if not ok then
        out[#out + 1] = path .. " !error " .. tostring(err)
    end
end

local function findRow(rows, id)
    local row = index(rows, id)
    if row == nil and type(id) == "number" then
        row = index(rows, tostring(id))
    elseif row == nil and type(id) == "string" and tonumber(id) then
        row = index(rows, tonumber(id))
    end
    return row
end

local function writeRowProbe()
    local out = { "[AbsruKsbcDump] row probe dumper=" .. M.DUMPER .. " version=" .. tostring(S.version),
        "at=" .. stamp(), "probe_ids=" .. table.concat(S.probeIds, ",") }
    local entry = getEntry()
    local manager = nil
    pcall(function() manager = Game and Game.TableDataManager end)
    local getRow = manager and index(manager, "GetRow")
    out[#out + 1] = "TableDataManager=" .. type(manager) .. " GetRow=" .. type(getRow)
    local firstIds = {}
    for _, name in ipairs(PROBE_TABLES) do
        local root = entry and index(entry, name)
        out[#out + 1] = ""
        out[#out + 1] = "== " .. name .. " type=" .. type(root)
            .. " root_keys=" .. table.concat(sampleKeys(root, 8), ",")
        local rows = index(root, "data")
        if rows == nil then
            rows = root
        end
        local ids = rawKeys(rows, 2)
        firstIds[name] = ids[1]
        for _, id in ipairs(S.probeIds) do
            if findRow(rows, id) ~= nil then
                ids[#ids + 1] = id
            end
        end
        for _, id in ipairs(ids) do
            local row = findRow(rows, id)
            out[#out + 1] = "## row " .. keyStr(id) .. " (" .. type(id) .. " key) raw: " .. type(row)
            typedDump(row, "", 1, 5, out, math.min(#out + 200, PROBE_LINES_MAX))
            if type(getRow) == "function" then
                local okRow, viaGetRow = pcall(getRow, manager, name, id)
                out[#out + 1] = "## row " .. keyStr(id) .. " GetRow: ok=" .. tostring(okRow)
                    .. " " .. (okRow and valueText(viaGetRow) or tostring(viaGetRow))
                if okRow then
                    typedDump(viaGetRow, "", 1, 5, out, math.min(#out + 200, PROBE_LINES_MAX))
                end
            end
        end
    end

    local tableData = nil
    pcall(function() tableData = Game and Game.TableData end)
    if tableData == nil then
        tableData = rawget(_G, "TableData")
    end
    out[#out + 1] = ""
    out[#out + 1] = "== Game.TableData type=" .. type(tableData)
    local getCut = tableData and index(tableData, "GetCutSceneDialogDataRow")
    out[#out + 1] = "GetCutSceneDialogDataRow=" .. type(getCut)
    if type(getCut) == "function" and firstIds.CutSceneDialogData ~= nil then
        for _, call in ipairs({ { "dot", false }, { "colon", true } }) do
            local okCut, cut
            if call[2] then
                okCut, cut = pcall(getCut, tableData, firstIds.CutSceneDialogData)
            else
                okCut, cut = pcall(getCut, firstIds.CutSceneDialogData)
            end
            out[#out + 1] = "## GetCutSceneDialogDataRow(" .. keyStr(firstIds.CutSceneDialogData) .. ") "
                .. call[1] .. ": ok=" .. tostring(okCut) .. " " .. (okCut and valueText(cut) or tostring(cut))
            if okCut then
                typedDump(cut, "", 1, 5, out, math.min(#out + 200, PROBE_LINES_MAX))
            end
        end
    end

    local dialogue = entry and index(entry, DIALOGUE_TABLE)
    local okCount, total = countKeys(S.ksbcpairs or pairs, dialogue)
    out[#out + 1] = ""
    out[#out + 1] = "== " .. DIALOGUE_TABLE .. " type=" .. type(dialogue) .. " keys_ok=" .. tostring(okCount)
        .. " keys=" .. tostring(total)
    local dlgIds = rawKeys(dialogue, 1)
    for _, id in ipairs(S.probeIds) do
        dlgIds[#dlgIds + 1] = id
    end
    for i, id in ipairs(dlgIds) do
        local asset = findRow(dialogue, id)
        out[#out + 1] = "## asset " .. keyStr(id) .. " (" .. type(id) .. " key): " .. type(asset)
        typedDump(asset, "", 1, S.dialogueDepth, out, math.min(#out + (i == 1 and 400 or 3000), PROBE_LINES_MAX))
    end
    out[#out + 1] = ""
    writeFile("ksbc_rows.txt", table.concat(out, "\n"))
end

local function sampleRow(name, lines)
    local entry = getEntry()
    local data = entry and index(entry, name)
    lines[#lines + 1] = name .. ": type=" .. type(data)
    local f, s, k0 = openIter(data)
    if not f then
        return
    end
    local ok, key, row = pcall(f, s, k0)
    if not ok or key == nil then
        lines[#lines + 1] = "  first row: " .. tostring(key)
        return
    end
    lines[#lines + 1] = "  first row key=" .. keyStr(key) .. " type=" .. type(row)
    local rf, rs, rk = openIter(row)
    if not rf then
        return
    end
    pcall(function()
        local shown, k = 0, rk
        while shown < 16 do
            local field, value = rf(rs, k)
            if field == nil then
                break
            end
            k = field
            shown = shown + 1
            local text = type(value) == "string" and value:sub(1, 80) or ""
            lines[#lines + 1] = "  " .. keyStr(field) .. " (" .. type(value) .. ") " .. text
        end
    end)
end

local function buildTableList()
    local entry = getEntry()
    local lines = {
        "[AbsruKsbcDump] probe",
        "version=" .. tostring(S.version),
        "at=" .. stamp(),
        "KsbcMgr=" .. type(Game and Game.KsbcMgr) .. " entry=" .. type(entry),
        "helpers ksbcpairs=" .. type(rawget(_G, "ksbcpairs"))
            .. " ksbcnext=" .. type(rawget(_G, "ksbcnext"))
            .. " ksbc2TableDeeply=" .. type(rawget(_G, "ksbc2TableDeeply"))
            .. " dumpKsbcTable=" .. type(rawget(_G, "dumpKsbcTable")),
    }
    local list, method = nil, nil
    local iterators = {}
    if type(rawget(_G, "ksbcpairs")) == "function" then
        iterators[#iterators + 1] = { "ksbcpairs", rawget(_G, "ksbcpairs") }
    end
    iterators[#iterators + 1] = { "pairs", pairs }
    for _, item in ipairs(iterators) do
        local ok, count, names, sample = countKeys(item[2], entry)
        lines[#lines + 1] = "entry " .. item[1] .. ": ok=" .. tostring(ok) .. " keys=" .. count
            .. " string_keys=" .. #names .. " sample=" .. table.concat(sample, ",")
        if list == nil and ok and #names >= 50 then
            list, method = names, "entry:" .. item[1]
        end
    end
    if list == nil then
        local okNames, names = pcall(require, "mods.cpdd_runtime_fixes.AbsruKsbcTables")
        if okNames and type(names) == "table" then
            list, method = {}, "anno"
            for i = 1, #names do
                list[i] = names[i]
            end
        else
            lines[#lines + 1] = "anno list unavailable: " .. tostring(names)
            list, method = {}, "none"
        end
    end
    table.sort(list)
    -- KSBC_Dialogue last (largest, deep); add it if the list does not have it.
    local filtered = {}
    for _, name in ipairs(list) do
        if name ~= DIALOGUE_TABLE then
            filtered[#filtered + 1] = name
        end
    end
    filtered[#filtered + 1] = DIALOGUE_TABLE
    lines[#lines + 1] = "list=" .. method .. " tables=" .. #filtered

    local dialogue = entry and index(entry, DIALOGUE_TABLE)
    lines[#lines + 1] = DIALOGUE_TABLE .. ": type=" .. type(dialogue)
    if dialogue ~= nil then
        local f, s, k0 = openIter(dialogue)
        local sample = {}
        if f then
            pcall(function()
                local k = k0
                while #sample < SAMPLE_KEYS do
                    local key = f(s, k)
                    if key == nil then
                        break
                    end
                    k = key
                    sample[#sample + 1] = keyStr(key)
                end
            end)
        end
        lines[#lines + 1] = "  iterable=" .. tostring(f ~= nil) .. " sample=" .. table.concat(sample, ",")
    end
    sampleRow("CutSceneDialogData", lines)
    sampleRow("DialogueTalkData", lines)
    lines[#lines + 1] = ""
    writeFile("ksbc_probe.txt", table.concat(lines, "\n"))
    return filtered, method
end

-- Main loop ------------------------------------------------------------------------

local function finishTable(J, kind, status, note)
    S.tableLines[#S.tableLines + 1] = table.concat({
        S.tables[S.ti], kind, tostring(J and J.rowsDone or 0), tostring(J and J.unique or 0),
        tostring(J and J.cjkAll or 0), status, ((note or ""):gsub("[\t\r\n]", " ")),
    }, "\t") .. "\n"
    S.job = nil
    S.ti = S.ti + 1
    S.skipNext = 0
end

local function openNextTable()
    local name = S.tables[S.ti]
    local entry = getEntry()
    local data = nil
    if entry ~= nil then
        data = index(entry, name)
    else
        local manager = nil
        pcall(function() manager = Game and Game.TableDataManager end)
        local getData = manager and manager.GetData
        if type(getData) == "function" then
            local ok, value = pcall(getData, manager, name)
            data = ok and value or nil
        end
    end
    if data == nil then
        finishTable(nil, "nil", "missing")
        return
    end
    -- v2: an ordinary table is { data = { [id] = row }, ... } (first in-game run); walk the
    -- rows under "data" so a row really is a row (node cap, resume, "r" = row id).
    local rows, wrapped = data, false
    local inner = index(data, "data")
    if type(inner) == "table" or type(inner) == "userdata" then
        rows, wrapped = inner, true
    end
    local rootKeys = wrapped and table.concat(sampleKeys(data, 8), ",") or nil
    local function resolve()
        local current = getEntry()
        local root = current and index(current, name)
        if wrapped then
            root = root and index(root, "data")
        end
        return root
    end
    local isDialogue = name == DIALOGUE_TABLE
    local J = newJob(name, rows,
        isDialogue and S.dialogueDepth or S.maxDepth,
        isDialogue and DIALOGUE_NODE_CAP or ROW_NODE_CAP,
        mainSink, entry ~= nil and resolve or nil)
    if J == nil then
        finishTable(nil, type(data), "not_iterable")
        return
    end
    J.kind = type(data) .. (wrapped and "/data" or "")
    J.rootKeys = rootKeys
    J.skip = S.skipNext or 0
    S.skipNext = 0
    S.job = J
end

local function writeDone()
    local found, missing, failed, rows, unique, iterErrors, truncated = 0, 0, 0, 0, 0, 0, 0
    local recovered, idxHits = 0, 0
    for _, line in ipairs(S.tableLines) do
        local r, u, status, note = line:match(
            "^[^\t]*\t[^\t]*\t([^\t]*)\t([^\t]*)\t[^\t]*\t([^\t]*)\t([^\n]*)")
        if status == "missing" then
            missing = missing + 1
        elseif status == "ok" then
            found = found + 1
        else
            failed = failed + 1
        end
        rows = rows + (tonumber(r) or 0)
        unique = unique + (tonumber(u) or 0)
        local e = note and tonumber(note:match("iter_errors=(%d+)")) or 0
        local t = note and tonumber(note:match("truncated=(%d+)")) or 0
        iterErrors, truncated = iterErrors + e, truncated + t
        recovered = recovered + (note and tonumber(note:match("recovered=(%d+)")) or 0)
        idxHits = idxHits + (note and tonumber(note:match("idx_hits=(%d+)")) or 0)
    end
    writeFile("ksbc_done.txt", table.concat({
        "[AbsruKsbcDump] done",
        "dumper=" .. M.DUMPER,
        "version=" .. tostring(S.version),
        "recovered=" .. recovered,
        "idx_hits=" .. idxHits,
        "list=" .. tostring(S.listMethod),
        "tables_listed=" .. tostring(#S.tables),
        "tables_ok=" .. found,
        "tables_missing=" .. missing,
        "tables_failed=" .. failed,
        "rows=" .. rows,
        "cjk_unique_sum=" .. unique,
        "records_written=" .. tostring(S.records),
        "parts=" .. tostring(S.partNo),
        "iter_errors=" .. iterErrors,
        "truncated_rows=" .. truncated,
        "errors=" .. tostring(S.errorCount or 0),
        "sessions=" .. tostring(S.sessions),
        "at=" .. stamp(),
        "",
    }, "\n"))
end

local function dumpQuantum()
    local deadline = nowMs() + S.budgetMs
    local cap = S.nodesPerTick
    while S.ti <= #S.tables do
        if S.job == nil then
            openNextTable()
        else
            local J = S.job
            local phase = stepJob(J, deadline, cap)
            if phase == "done" then
                local note = ""
                if J.iterErrors > 0 then
                    note = "iter_errors=" .. J.iterErrors .. " last=" .. tostring(J.lastIterError):sub(1, 200)
                end
                if J.truncated > 0 then
                    note = note .. " truncated=" .. J.truncated
                end
                if J.recovered > 0 then
                    note = note .. " recovered=" .. J.recovered
                end
                if J.idxHits > 0 then
                    note = note .. " idx_hits=" .. J.idxHits
                end
                if J.rootKeys and J.rootKeys ~= "data" then
                    note = note .. " root_keys=" .. J.rootKeys
                end
                finishTable(J, J.kind, "ok", note)
            else
                break
            end
        end
        if nowMs() >= deadline or cap then
            break
        end
    end
    if S.ti > #S.tables then
        S.done = true
        S.flush(false)
        writeDone()
        return "done"
    end
    if (nowMs() - (S.lastFlushMs or 0)) >= (S.flushMs or FLUSH_MS) then
        S.flush(false)
    end
    return "yield"
end

-- Resume -------------------------------------------------------------------------

local function tryResume()
    local p = parseKv(readFile("ksbc_progress.txt"))
    S.sessions = (tonumber(p.sessions) or 0) + 1
    if p.status ~= nil and p.dumper ~= M.DUMPER then
        -- written by another dumper version (v1 has no dumper= line): start over; its
        -- higher-numbered parts are ignored by KsbcTextAudit.ps1 (part= in this file)
        S.sessions = 1
        return "fresh"
    end
    if p.status == "done" and not S.restart then
        return "done"
    end
    if p.status ~= "running" or S.restart then
        return "fresh"
    end
    local idx = nil
    for i, name in ipairs(S.tables) do
        if name == p.table then
            idx = i
            break
        end
    end
    if idx == nil then
        return "fresh"
    end
    S.ti = idx
    S.skipNext = tonumber(p.rows_done) or 0
    S.partNo = (tonumber(p.part) or 0) + 1
    S.records = tonumber(p.records) or 0
    local old = readFile("ksbc_tables.tsv")
    if old then
        local first = true
        for line in old:gmatch("[^\n]+") do
            if first then
                first = false
            else
                S.tableLines[#S.tableLines + 1] = line .. "\n"
            end
        end
    end
    return "resumed"
end

-- Dialogue assets loaded during play ---------------------------------------------

local function loadedSink(line)
    local lines = S.dlgLines
    lines[#lines + 1] = line
    S.dlgBytes = S.dlgBytes + #line
end

-- via: which DialogueLoader method returned the asset. Every call is listed in
-- ksbc_dialogue_state.txt (name, method, asset type, CJK lines), even without text.
local function captureDialogue(assetName, asset, via)
    if S.disabled then
        return
    end
    local key = tostring(assetName)
    local seenKey = key .. "|" .. tostring(via)
    if S.dlgSeen[seenKey] then
        return
    end
    S.dlgSeen[seenKey] = true
    local lines = 0
    local J = asset ~= nil and newJob("dialogue_loaded", { [key] = asset }, S.dialogueDepth,
        LOADED_NODE_CAP, loadedSink) or nil
    if J ~= nil then
        stepJob(J, math.huge, nil)
        lines = J.cjkAll
    end
    S.dlgAssets = S.dlgAssets + 1
    if #S.dlgCalls < 400 then
        S.dlgCalls[#S.dlgCalls + 1] = key .. "\t" .. tostring(via) .. "\t" .. type(asset) .. "\tcjk=" .. lines
            .. "\t" .. stamp()
    end
    if #S.dlgLines > 0 then
        writeFile(string.format("ksbc_dialogue_loaded-%03d.jsonl", S.dlgPart), table.concat(S.dlgLines))
    end
    writeFile("ksbc_dialogue_state.txt", "part=" .. S.dlgPart .. "\nassets=" .. S.dlgAssets
        .. "\nlast=" .. key .. "\nat=" .. stamp() .. "\nhooks=" .. tostring(S.dialogueHook)
        .. "\n# name\tmethod\tasset type\tcjk lines\tat\n" .. table.concat(S.dlgCalls, "\n") .. "\n")
    if S.dlgBytes >= S.partCap then
        S.dlgPart = S.dlgPart + 1
        S.dlgLines, S.dlgBytes = {}, 0
    end
end

local function wrapDialogueLoader(value, environment)
    local class = nil
    if type(value) == "table" and value.LoadKSBCAsset ~= nil then
        class = value
    elseif type(value) == "table" and type(value.DialogueLoader) == "table" then
        class = value.DialogueLoader
    elseif type(environment) == "table" and type(environment.DialogueLoader) == "table" then
        class = environment.DialogueLoader
    else
        class = rawget(_G, "DialogueLoader")
    end
    if type(class) ~= "table" or class.__absruKsbcDump == true then
        return value
    end
    -- Errors of the originals propagate unchanged; all results are returned as is.
    local function after(via, assetName, ...)
        local okCap, err = pcall(captureDialogue, assetName, (...), via)
        if not okCap then
            noteError("dialogue_loaded " .. tostring(assetName), err)
        end
        return ...
    end
    local wrapped = {}
    for _, method in ipairs({ "Load", "LoadKSBCAsset", "LoadLuaAsset" }) do
        local original = class[method]
        if type(original) == "function" then
            class[method] = function(self, assetName, ...)
                return after(method, assetName, original(self, assetName, ...))
            end
            wrapped[#wrapped + 1] = method
        end
    end
    class.__absruKsbcDump = true
    S.dialogueHook = "installed:" .. table.concat(wrapped, ",")
    return value
end

-- Timer + arming -------------------------------------------------------------------

local function schedule(delay, step)
    local manager = nil
    pcall(function() manager = Game and Game.NewUIManager end)
    local addTimer = manager and index(manager, "AddTimerWithFunction")
    if type(addTimer) ~= "function" then
        return false
    end
    local ok, result = pcall(addTimer, manager, delay, 1, function()
        local stepOk, err = pcall(step)
        if not stepOk then
            pcall(fatal, "tick", err)
        end
    end)
    return ok and result ~= false
end

local function worldReady()
    local me = nil
    pcall(function() me = Game and Game.me end)
    return me ~= nil and getEntry() ~= nil
end

local function tick()
    if S.done or S.disabled then
        return
    end
    if not S.setupDone then
        S.ksbcpairs = rawget(_G, "ksbcpairs")
        S.tables, S.listMethod = buildTableList()
        local okProbe, probeErr = pcall(writeRowProbe)
        if not okProbe then
            noteError("row probe", probeErr)
        end
        S.ti, S.partNo, S.records, S.parts = 1, 1, 0, 1
        S.partLines, S.partBytes, S.tableLines = {}, 0, {}
        local resume = tryResume()
        S.setupDone = true
        S.resume = resume
        if resume == "done" then
            S.done = true
            writeFile("ksbc_start.txt", "[AbsruKsbcDump] already done (ksbc_progress.txt status=done);"
                .. " set KsbcTextDumpRestart = true to start over\nat=" .. stamp() .. "\n")
            return
        end
        writeProgress("running")
        schedule(0, tick)
        return
    end
    if dumpQuantum() == "yield" then
        schedule(0, tick)
    end
end

local function waitWorld()
    if S.done or S.disabled then
        return
    end
    if not worldReady() then
        schedule(POLL_SEC, waitWorld)
        return
    end
    writeFile("ksbc_start.txt", table.concat({
        "[AbsruKsbcDump] world ready, walk starts in " .. tostring(S.delaySec) .. " s",
        "version=" .. tostring(S.version),
        "armed_by=" .. tostring(S.armedBy),
        "budget_ms=" .. tostring(S.budgetMs) .. " max_depth=" .. tostring(S.maxDepth)
            .. " dialogue_depth=" .. tostring(S.dialogueDepth) .. " part_kb=" .. tostring(S.partCap / 1024),
        "dialogue_hook=" .. tostring(S.dialogueHook),
        "dir=" .. tostring(S.dir),
        "at=" .. stamp(),
        "",
    }, "\n"))
    schedule(S.delaySec, tick)
end

local function arm(by)
    if S.armed or S.disabled or S.done then
        return S.armed
    end
    if not schedule(1, waitWorld) then
        return false  -- no timer yet; OnPanelOpen retries
    end
    S.armed = true
    S.armedBy = by
    return true
end

function M.Start(loader, runtimeFixes, version)
    if S.started then
        return not S.disabled
    end
    S.started = true
    local df = type(loader) == "table" and loader.DevFlags or nil
    if type(df) ~= "table" or not df.KsbcTextDump then
        S.disabled = true
        return false
    end
    S.version = tostring(version)
    S.budgetMs = math.max(0.5, tonumber(df.KsbcBudgetMs) or 2)
    S.delaySec = math.max(0, tonumber(df.KsbcDelaySec) or 20)
    S.maxDepth = math.max(1, math.floor(tonumber(df.KsbcMaxDepth) or 6))
    S.dialogueDepth = math.max(1, math.floor(tonumber(df.KsbcDialogueDepth) or 16))
    S.partCap = math.max(16, tonumber(df.KsbcPartKB) or 1024) * 1024
    S.restart = df.KsbcTextDumpRestart == true
    -- Test hooks for the mock run (docs/DIAGNOSTICS.md): steps per tick, flush period.
    if tonumber(df.KsbcNodesPerTick) then
        S.nodesPerTick = math.max(1, math.floor(tonumber(df.KsbcNodesPerTick)))
    end
    if tonumber(df.KsbcFlushMs) then
        S.flushMs = math.max(0, tonumber(df.KsbcFlushMs))
    end
    S.probeIds = {}
    if type(df.KsbcProbeIds) == "table" then
        for _, id in ipairs(df.KsbcProbeIds) do
            S.probeIds[#S.probeIds + 1] = id
        end
    else
        S.probeIds[1] = 10038034  -- NoCamera bar dialogue of TASK-061
    end
    S.sessions = 1
    S.dlgSeen, S.dlgLines, S.dlgBytes, S.dlgAssets, S.dlgPart = {}, {}, 0, 0, 1
    S.dlgCalls = {}

    local library = importSafe("LuaFunctionLibrary")
    if library ~= nil and type(library.SaveStringContentToFile) == "function" then
        S.save = library.SaveStringContentToFile
        if type(library.LoadFile) == "function" then
            S.load = library.LoadFile
        end
        local root = type(loader) == "table" and loader.Root or nil
        if type(root) == "string" and root ~= "" then
            S.dir = (root:gsub("(.)//+", "%1/")) .. "logs/ksbc/"
        end
    end
    if type(S.save) ~= "function" or type(S.dir) ~= "string" then
        S.disabled = true
        return false
    end
    local dlgState = parseKv(readFile("ksbc_dialogue_state.txt"))
    S.dlgPart = (tonumber(dlgState.part) or 0) + 1

    S.dialogueHook = "not_registered"
    if type(loader.AfterLoad) == "function" then
        local ok, err = pcall(loader.AfterLoad, DIALOGUE_LOADER_MODULE, function(value, environment)
            local okWrap, result = pcall(wrapDialogueLoader, value, environment)
            if not okWrap then
                noteError("wrap DialogueLoader", result)
                return value
            end
            return result
        end, 3000000, "absru.ksbc-dump.dialogue-loader")
        S.dialogueHook = ok and "registered" or ("register_failed: " .. tostring(err))
    end
    writeFile("ksbc_load.txt", "[AbsruKsbcDump] load budget_ms=" .. tostring(S.budgetMs)
        .. " delay_s=" .. tostring(S.delaySec) .. " restart=" .. tostring(S.restart)
        .. " load_file=" .. tostring(S.load ~= nil) .. " dialogue_hook=" .. tostring(S.dialogueHook)
        .. " dir=" .. tostring(S.dir) .. " at=" .. stamp() .. "\n")

    -- No frame timer exists at load; arm("start") tries anyway, OnPanelOpen arms later.
    pcall(arm, "start")
    return true
end

-- Fallback: once any UI panel opens, a frame timer exists; arm the walk if Start could not.
function M.OnPanelOpen()
    if not S.started or S.disabled or S.done or S.armed then
        return
    end
    pcall(arm, "panel")
end

M.State = S
M._stepJob, M._newJob, M._captureDialogue = stepJob, newJob, captureDialogue

return M
