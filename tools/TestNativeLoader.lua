local bytes, mode = ...
local entry = assert(loadstring(bytes, "@entry"))
local original, errors, reads = {}, {}, 0
package.preload["Launch.Base.LaunchStringExt"] = function() return original end
LaunchLog = {Info=function() end, Error=function(s) errors[#errors+1] = tostring(s) end}
Log = LaunchLog
local file = {
    GetFilePath = function() return "patch_payload/Saved/" end,
    LoadFile = function(path)
        reads = reads + 1
        if path:find("cpdd_patcher_settings",1,true) then
            return 'return { DpsMeterMode = "off", DesktopChatUI = false, Dlss5Unlock = false }'
        end
        if path:find("absoluteru_dev",1,true) and mode == "settings" then
            return 'return { Enabled = false, -- comment\n Slots=5, Nested={"a",false}, }'
        end
        if path:find("cpdd_user_settings",1,true) then return "return os.exit()" end
        assert(not path:find("..",1,true))
        local input = io.open(path, "rb")
        if not input then return nil end
        local text = input:read("*a")
        input:close()
        return text
    end
}
function import(name)
    if mode == "failure" then error("injected failure") end
    if name == "BlueprintPathsLibrary" then return {ProjectSavedDir=function() return "" end} end
    if name == "LuaFunctionLibrary" then return file end
    return {}
end
local attempts = 0
local function denied() attempts = attempts + 1; error("source disabled") end
load, loadfile, loadstring, dofile = denied, denied, denied, denied
assert(entry() == original, "lost original LaunchStringExt")
assert(attempts == 0, "source compilation attempted")
if mode == "failure" then
    assert(#errors == 1 and errors[1]:find("injected failure",1,true))
else
    local loader = assert(LOMModLoader, table.concat(errors,"\n"))
    assert(loader.PatcherSettings.DpsMeterMode == "off", table.concat(errors,"\n"))
    assert(next(loader.UserSettings) == nil)
    assert(#loader.Manifest.Load >= 7)
    for _, name in ipairs(loader.Manifest.Load) do
        assert(loader.ReadCompatibleChunk("lua/" .. name:gsub("%.", "/") .. ".lua"))
    end
    local runtime = package.loaded["mods.cpdd_runtime_fixes.Init"]
    assert(type(runtime) == "table" and runtime.Version, table.concat(errors,"\n"))
    if mode == "settings" then
        local flags = assert(loader.LoadExternal("absoluteru_dev"))
        assert(flags.Slots == 5 and flags.Nested[2] == false)
    end
    assert(#errors == 0, table.concat(errors,"\n"))
    if mode == "normal" then
        local name = "Data.Excel.LanguageData.StringDB_CN_Data_achievement"
        local cn, ru = "%Y年%m月%d日 %H：%M", "%d.%m.%Y %H:%M"
        local sample = {data={sample=cn, unknown="ABSENT_IN_TRANSLATION"}}
        package.loaded[name] = sample
        assert(loader.ReapplyOverlay(name,true))
        assert(sample.data.sample == ru and sample.data.unknown == "ABSENT_IN_TRANSLATION")
        assert(runtime.LookupGeminiText(cn) == ru)
        assert(runtime.PerformanceMetrics.DataLoads >= 3)
        assert(attempts == 0)
    end
end
return "PASS " .. mode .. " source attempts=" .. attempts .. " reads=" .. reads
