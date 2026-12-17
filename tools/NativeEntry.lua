-- Compiled as one C7 chunk. Factories are declared before any locals in scope
-- so each module has its own globals, locals and varargs, as with require.
local modules = {
    -- @MODULES@
}
local original = require("Launch.Base.LaunchStringExt")

-- Read installer and dev settings as literal tables, never executable code.
local function settings(text)
    local pos = 1
    local function take(pattern)
        while true do
            pos = text:find("%S", pos) or #text + 1
            if text:sub(pos, pos + 1) ~= "--" then break end
            pos = text:find("\n", pos, true) or #text + 1
        end
        local token = text:match("^" .. pattern, pos)
        if token then pos = pos + #token end
        return token
    end
    local function value(depth)
        assert(depth < 32, "settings nesting")
        if take("{") then
            local out = {}
            while not take("}") do
                local key
                if take("%[") then
                    key = value(depth + 1)
                    assert(take("%]") and take("="))
                else
                    local start = pos
                    key = take("[%a_][%w_]*")
                    if not key or not take("=") then key, pos = #out + 1, start end
                end
                out[key] = value(depth + 1)
                if not take("[,;]") then assert(take("}")) break end
            end
            return out
        end
        local q = take("[\"']")
        if q then
            local parts = {}
            while true do
                local c = text:sub(pos, pos)
                pos = pos + 1
                if c == q then return table.concat(parts) end
                assert(c ~= "" and c ~= "\n", "unterminated setting")
                if c == "\\" then
                    local escapes = {n="\n", r="\r", t="\t", ["\\"]="\\", ['"']='"', ["'"]="'"}
                    c = assert(escapes[text:sub(pos, pos)], "invalid escape")
                    pos = pos + 1
                end
                parts[#parts+1] = c
            end
        end
        if take("true") then return true end
        if take("false") then return false end
        return assert(tonumber(take("[+%-]?[%d%.]+") or ""), "invalid setting")
    end
    assert(take("return%f[^%w_]"))
    local result = value(0)
    take(";")
    assert(type(result) == "table" and not take("."), "invalid settings")
    return result
end

local function start()
    local path = import("LuaFunctionLibrary").GetFilePath(import("BlueprintPathsLibrary").ProjectSavedDir())
    LaunchLog.Info("[LOMModLoader] bootstrap path=" .. path .. "/Mods/bootstrap.lua (embedded C7)")
    modules["bootstrap.lua"](modules, settings)
end

local ok, message = pcall(start)
if not ok then
    pcall(function() LaunchLog.Error("[LOMModLoader] bootstrap failed: " .. tostring(message)) end)
end
return original
